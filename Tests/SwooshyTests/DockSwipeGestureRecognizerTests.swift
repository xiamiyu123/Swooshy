import CoreGraphics
import CMultitouchShim
import Foundation
import Testing
@testable import Swooshy

struct DockSwipeGestureRecognizerTests {
    private final class DeferredDrainScheduler {
        private var operations: [@MainActor () -> Void] = []

        var scheduledCount: Int {
            operations.count
        }

        func schedule(_ operation: @escaping @MainActor () -> Void) {
            operations.append(operation)
        }

        func runAll() {
            while !operations.isEmpty {
                let operation = operations.removeFirst()
                MainActor.assumeIsolated {
                    operation()
                }
            }
        }
    }

    private final class MultitouchMonitorFixture {
        private let scheduler: DeferredDrainScheduler
        private let monitor: MultitouchInputMonitor
        private(set) var deliveredFrames: [TrackpadTouchFrame] = []

        init() {
            let scheduler = DeferredDrainScheduler()
            self.scheduler = scheduler
            monitor = MultitouchInputMonitor(
                scheduleDrain: { operation in
                    scheduler.schedule(operation)
                },
                startMonitoring: { _ in true },
                stopMonitoring: {}
            )
            monitor.onFrame = { [weak self] frame in
                self?.deliveredFrames.append(frame)
            }
            // Frames only drain while monitoring is active, mirroring the live
            // hardware path. Start here so the delivery tests exercise the
            // monitoring=true state.
            monitor.startIfAvailable()
        }

        var scheduledCount: Int {
            scheduler.scheduledCount
        }

        func runScheduledFrames() {
            scheduler.runAll()
        }

        func start() {
            monitor.startIfAvailable()
        }

        func stop() {
            monitor.stop()
        }

        func receiveZeroTouchPayload(timestamp: Double) {
            monitor.receiveCallbackPayload(
                fingers: nil,
                fingerCount: 0,
                timestamp: timestamp
            )
        }

        func receiveTwoFingerPayload(
            firstIdentifier: Int = 1,
            firstPosition: CGPoint,
            secondIdentifier: Int = 2,
            secondPosition: CGPoint,
            timestamp: Double
        ) {
            receiveTouchPayload(
                [
                    (identifier: firstIdentifier, position: firstPosition),
                    (identifier: secondIdentifier, position: secondPosition),
                ],
                timestamp: timestamp
            )
        }

        func receiveThreeFingerPayload(timestamp: Double) {
            receiveTouchPayload(
                [
                    (identifier: 1, position: CGPoint(x: 0.20, y: 0.30)),
                    (identifier: 2, position: CGPoint(x: 0.40, y: 0.50)),
                    (identifier: 3, position: CGPoint(x: 0.60, y: 0.70)),
                ],
                timestamp: timestamp
            )
        }

        private func receiveTouchPayload(
            _ touches: [(identifier: Int, position: CGPoint)],
            timestamp: Double
        ) {
            withUnsafeTemporaryAllocation(of: SwooshyMTFinger.self, capacity: touches.count) { buffer in
                buffer.initialize(repeating: SwooshyMTFinger())
                for (index, touch) in touches.enumerated() {
                    buffer[index].identifier = Int32(touch.identifier)
                    buffer[index].state = 4
                    buffer[index].normalized.position = multitouchPoint(touch.position)
                }

                monitor.receiveCallbackPayload(
                    fingers: buffer.baseAddress,
                    fingerCount: touches.count,
                    timestamp: timestamp
                )
            }
        }

        private func multitouchPoint(_ point: CGPoint) -> SwooshyMTPoint {
            SwooshyMTPoint(x: Float(point.x), y: Float(point.y))
        }
    }

    @MainActor
    private final class FakeMultitouchDeviceObserver: MultitouchDeviceObserving {
        var onDeviceConfigurationChanged: (@MainActor () -> Void)?
        private(set) var startCount = 0
        private(set) var stopCount = 0

        func start() {
            startCount += 1
        }

        func stop() {
            stopCount += 1
        }

        func emitDeviceConfigurationChanged() {
            onDeviceConfigurationChanged?()
        }
    }

    @MainActor
    private final class RestartGate {
        var isEnabled = true
    }

    private func expect(_ point: CGPoint, approximatelyEquals expected: CGPoint) {
        #expect(abs(point.x - expected.x) < 0.0001)
        #expect(abs(point.y - expected.y) < 0.0001)
    }

    private func target(
        dockItemName: String,
        processIdentifier: pid_t = 42,
        bundleIdentifier: String? = nil
    ) -> InteractionTarget {
        let appIdentity = AppIdentity(
            bundleURL: URL(fileURLWithPath: "/Applications/\(dockItemName).app"),
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier,
            localizedName: dockItemName
        )!
        return .application(appIdentity, source: .dockAppItem(DockItemHandle()))
    }

    private func touchFrame(
        _ touches: (identifier: Int, position: CGPoint)...,
        timestamp: TimeInterval
    ) -> TrackpadTouchFrame {
        TrackpadTouchFrame(
            touches: touches.map {
                TrackpadTouchSample(identifier: $0.identifier, position: $0.position)
            },
            timestamp: timestamp
        )
    }

    private func oneFingerFrame(
        _ point: CGPoint,
        identifier: Int = 1,
        timestamp: TimeInterval
    ) -> TrackpadTouchFrame {
        touchFrame((identifier: identifier, position: point), timestamp: timestamp)
    }

    private func noTouchFrame(timestamp: TimeInterval) -> TrackpadTouchFrame {
        TrackpadTouchFrame(touches: [], timestamp: timestamp)
    }

    private func twoFingerFrame(
        _ firstPoint: CGPoint,
        _ secondPoint: CGPoint,
        timestamp: TimeInterval
    ) -> TrackpadTouchFrame {
        touchFrame(
            (identifier: 1, position: firstPoint),
            (identifier: 2, position: secondPoint),
            timestamp: timestamp
        )
    }

    @Test
    func targetCaptureRecognizerDetectsPinchInWithoutHoveredApplication() {
        var recognizer = GestureTargetCaptureRecognizer()

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.25, y: 0.5),
                    CGPoint(x: 0.75, y: 0.5),
                    timestamp: 0
                )
            ) == nil
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.42, y: 0.5),
                    CGPoint(x: 0.58, y: 0.5),
                    timestamp: 0.1
                )
            ) == .pinchIn
        )
        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.44, y: 0.5),
                    CGPoint(x: 0.56, y: 0.5),
                    timestamp: 0.2
                )
            ) == nil
        )
    }

    @Test
    func targetCaptureRecognizerDetectsPinchOutAfterReset() {
        var recognizer = GestureTargetCaptureRecognizer()

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.45, y: 0.5),
                CGPoint(x: 0.55, y: 0.5),
                timestamp: 0
            )
        )
        _ = recognizer.process(frame: noTouchFrame(timestamp: 0.1))

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.45, y: 0.5),
                    CGPoint(x: 0.55, y: 0.5),
                    timestamp: 0.2
                )
            ) == nil
        )
        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.25, y: 0.5),
                    CGPoint(x: 0.75, y: 0.5),
                    timestamp: 0.3
                )
            ) == .pinchOut
        )
    }

    @Test
    func leftwardTwoFingerSwipeCyclesHoveredApplicationForward() {
        var recognizer = DockGestureRecognizer()
        let finder = target(
            dockItemName: "Finder",
            processIdentifier: 100,
            bundleIdentifier: "com.apple.finder"
        )

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.7, y: 0.5),
                CGPoint(x: 0.85, y: 0.5),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.5, y: 0.51),
                    CGPoint(x: 0.65, y: 0.49),
                    timestamp: 0.1
                ),
                hoveredApplication: finder
            ) == .swipeLeft(application: finder)
        )
    }

    @Test
    func rightwardTwoFingerSwipeCyclesHoveredApplicationBackward() {
        var recognizer = DockGestureRecognizer()
        let arc = target(
            dockItemName: "Arc",
            processIdentifier: 103,
            bundleIdentifier: "company.thebrowser.Browser"
        )

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.2, y: 0.45),
                CGPoint(x: 0.35, y: 0.45),
                timestamp: 0
            ),
            hoveredApplication: arc
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.37, y: 0.44),
                    CGPoint(x: 0.52, y: 0.46),
                    timestamp: 0.1
                ),
                hoveredApplication: arc
            ) == .swipeRight(application: arc)
        )
    }

    @Test
    func downwardTwoFingerSwipeMinimizesHoveredApplication() {
        var recognizer = DockGestureRecognizer()
        let finder = target(
            dockItemName: "Finder",
            processIdentifier: 100,
            bundleIdentifier: "com.apple.finder"
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.4, y: 0.7),
                    CGPoint(x: 0.6, y: 0.7),
                    timestamp: 0
                ),
                hoveredApplication: finder
            ) == nil
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.42, y: 0.55),
                    CGPoint(x: 0.62, y: 0.54),
                    timestamp: 0.1
                ),
                hoveredApplication: finder
            ) == .swipeDown(application: finder)
        )
    }

    @Test
    func upwardTwoFingerSwipeRestoresHoveredApplication() {
        var recognizer = DockGestureRecognizer()
        let ghostty = target(
            dockItemName: "Ghostty",
            processIdentifier: 101,
            bundleIdentifier: "com.mitchellh.ghostty"
        )

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.35, y: 0.35),
                CGPoint(x: 0.55, y: 0.35),
                timestamp: 0
            ),
            hoveredApplication: ghostty
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.36, y: 0.5),
                    CGPoint(x: 0.56, y: 0.52),
                    timestamp: 0.1
                ),
                hoveredApplication: ghostty
            ) == .swipeUp(application: ghostty)
        )
    }

    @Test
    func inwardTwoFingerPinchProducesPinchGesture() {
        var recognizer = DockGestureRecognizer()
        let preview = target(
            dockItemName: "Preview",
            processIdentifier: 102,
            bundleIdentifier: "com.apple.Preview"
        )

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.2, y: 0.5),
                CGPoint(x: 0.8, y: 0.5),
                timestamp: 0
            ),
            hoveredApplication: preview
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.36, y: 0.5),
                    CGPoint(x: 0.64, y: 0.5),
                    timestamp: 0.1
                ),
                hoveredApplication: preview
            ) == .pinchIn(application: preview)
        )
    }

    @Test
    func gestureRequiresHoveredApplicationAtStart() {
        var recognizer = DockGestureRecognizer()

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.4, y: 0.4),
                    CGPoint(x: 0.5, y: 0.4),
                    timestamp: 0
                ),
                hoveredApplication: nil
            ) == nil
        )
    }

    @Test
    func horizontalSwipeRequiresHorizontalBias() {
        var recognizer = DockGestureRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.6, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.52, y: 0.55),
                    CGPoint(x: 0.72, y: 0.53),
                    timestamp: 0.1
                ),
                hoveredApplication: finder
            ) == nil
        )
    }

    @Test
    func recognizerOnlyRequiresHoveredApplicationBeforeSessionStarts() {
        var recognizer = DockGestureRecognizer()
        let finder = target(dockItemName: "Finder")

        #expect(recognizer.requiresHoveredApplication)

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.3, y: 0.3),
                CGPoint(x: 0.5, y: 0.3),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(!recognizer.requiresHoveredApplication)

        _ = recognizer.process(
            frame: oneFingerFrame(CGPoint(x: 0.35, y: 0.35), timestamp: 0.1),
            hoveredApplication: nil
        )

        #expect(recognizer.requiresHoveredApplication)
    }

    @Test
    func predictedEventMatchesSwipeWithoutMutatingRecognizerState() {
        var recognizer = DockGestureRecognizer()
        let finder = target(dockItemName: "Finder")
        let startFrame = twoFingerFrame(
            CGPoint(x: 0.3, y: 0.3),
            CGPoint(x: 0.5, y: 0.3),
            timestamp: 0
        )
        let swipeFrame = twoFingerFrame(
            CGPoint(x: 0.45, y: 0.31),
            CGPoint(x: 0.65, y: 0.3),
            timestamp: 0.1
        )

        _ = recognizer.process(frame: startFrame, hoveredApplication: finder)

        #expect(
            recognizer.predictedEvent(
                frame: swipeFrame,
                hoveredApplication: nil
            ) == .swipeRight(application: finder)
        )
        #expect(
            recognizer.process(
                frame: swipeFrame,
                hoveredApplication: nil
            ) == .swipeRight(application: finder)
        )
    }

    @Test
    func predictedEventReturnsNilWhenGestureWouldNotTrigger() {
        var recognizer = DockGestureRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.3, y: 0.3),
                CGPoint(x: 0.5, y: 0.3),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(
            recognizer.predictedEvent(
                frame: twoFingerFrame(
                    CGPoint(x: 0.32, y: 0.31),
                    CGPoint(x: 0.52, y: 0.31),
                    timestamp: 0.1
                ),
                hoveredApplication: nil
            ) == nil
        )
    }

    @Test
    func titleBarCornerDragRecognizerActivatesAfterLongPressBeforeMovement() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.4, y: 0.4),
                    CGPoint(x: 0.55, y: 0.4),
                    timestamp: 0
                ),
                hoveredApplication: finder
            ) == nil
        )

        let event = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.402, y: 0.4),
                CGPoint(x: 0.552, y: 0.402),
                timestamp: 1.6
            ),
            hoveredApplication: finder
        )

        guard case .began(let application, let startAveragePoint, let currentAveragePoint) = event else {
            Issue.record("Expected corner drag recognizer to begin after the hold threshold")
            return
        }
        #expect(application == finder)
        expect(startAveragePoint, approximatelyEquals: CGPoint(x: 0.475, y: 0.4))
        expect(currentAveragePoint, approximatelyEquals: CGPoint(x: 0.477, y: 0.401))

        #expect(recognizer.isActive)
    }

    @Test
    func titleBarCornerDragRecognizerOnlyRequiresHoveredApplicationBeforeSessionStarts() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        #expect(recognizer.requiresHoveredApplication)

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(!recognizer.requiresHoveredApplication)

        _ = recognizer.process(
            frame: noTouchFrame(timestamp: 0.2),
            hoveredApplication: nil
        )

        #expect(recognizer.requiresHoveredApplication)
    }

    @Test
    func titleBarCornerDragRecognizerActivatesOnFirstDragFrameAfterHoldThreshold() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        let event = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.47, y: 0.41),
                CGPoint(x: 0.62, y: 0.41),
                timestamp: 1.55
            ),
            hoveredApplication: finder
        )

        guard case .began(let application, let startAveragePoint, let currentAveragePoint) = event else {
            Issue.record("Expected the first post-hold drag frame to activate corner drag mode")
            return
        }
        #expect(application == finder)
        expect(startAveragePoint, approximatelyEquals: CGPoint(x: 0.475, y: 0.4))
        expect(currentAveragePoint, approximatelyEquals: CGPoint(x: 0.545, y: 0.41))
    }

    @Test
    func titleBarCornerDragRecognizerResetsHoldWhenFingersMoveTooSoon() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.46, y: 0.4),
                    CGPoint(x: 0.61, y: 0.4),
                    timestamp: 0.1
                ),
                hoveredApplication: finder
            ) == nil
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.462, y: 0.4),
                    CGPoint(x: 0.612, y: 0.401),
                    timestamp: 1.7
                ),
                hoveredApplication: finder
            ) == .began(
                application: finder,
                startAveragePoint: CGPoint(x: 0.535, y: 0.4),
                currentAveragePoint: CGPoint(x: 0.537, y: 0.4005)
            )
        )
    }

    @Test
    func titleBarCornerDragRecognizerReportsChangedTouchTranslationWhileActive() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )
        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.402, y: 0.4),
                CGPoint(x: 0.552, y: 0.402),
                timestamp: 1.6
            ),
            hoveredApplication: finder
        )

        let event = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.34, y: 0.48),
                CGPoint(x: 0.49, y: 0.5),
                timestamp: 1.7
            ),
            hoveredApplication: finder
        )

        guard case .changed(let application, let startAveragePoint, let currentAveragePoint) = event else {
            Issue.record("Expected active corner drag recognizer to report changed touch positions")
            return
        }
        #expect(application == finder)
        expect(startAveragePoint, approximatelyEquals: CGPoint(x: 0.475, y: 0.4))
        expect(currentAveragePoint, approximatelyEquals: CGPoint(x: 0.415, y: 0.49))
    }

    @Test
    func cornerDragActionUsesDiagonalTouchTranslation() {
        #expect(
            cornerDragAction(
                forTouchTranslation: CGPoint(x: -0.09, y: 0.08),
                threshold: 0.06
            ) == .topLeftQuarter
        )
        #expect(
            cornerDragAction(
                forTouchTranslation: CGPoint(x: 0.1, y: 0.09),
                threshold: 0.06
            ) == .topRightQuarter
        )
        #expect(
            cornerDragAction(
                forTouchTranslation: CGPoint(x: -0.08, y: -0.1),
                threshold: 0.06
            ) == .bottomLeftQuarter
        )
        #expect(
            cornerDragAction(
                forTouchTranslation: CGPoint(x: 0.09, y: -0.08),
                threshold: 0.06
            ) == .bottomRightQuarter
        )
        #expect(
            cornerDragAction(
                forTouchTranslation: CGPoint(x: 0.12, y: 0.02),
                threshold: 0.06
            ) == nil
        )
    }

    @Test
    func cornerDragTransitionUsesCurrentCornerAsReference() {
        let cases: [(action: WindowAction, translation: CGPoint, expected: WindowAction)] = [
            (.topLeftQuarter, CGPoint(x: 0.08, y: 0.02), .topRightQuarter),
            (.bottomLeftQuarter, CGPoint(x: 0.08, y: 0.02), .bottomRightQuarter),
            (.topRightQuarter, CGPoint(x: -0.08, y: 0.02), .topLeftQuarter),
            (.bottomRightQuarter, CGPoint(x: -0.08, y: 0.02), .bottomLeftQuarter),
            (.bottomLeftQuarter, CGPoint(x: 0.02, y: 0.1), .topLeftQuarter),
            (.bottomRightQuarter, CGPoint(x: 0.02, y: 0.1), .topRightQuarter),
            (.topLeftQuarter, CGPoint(x: 0.01, y: -0.09), .bottomLeftQuarter),
            (.topRightQuarter, CGPoint(x: 0.01, y: -0.09), .bottomRightQuarter),
            (.topLeftQuarter, CGPoint(x: 0.03, y: 0.01), .topLeftQuarter),
        ]

        for (action, translation, expected) in cases {
            #expect(
                cornerDragTransitionAction(
                    from: action,
                    forTouchTranslation: translation,
                    threshold: 0.06
                ) == expected
            )
        }
    }

    @Test
    func titleBarCornerDragRecognizerEndsWhenTouchesLift() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )
        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 1.6
            ),
            hoveredApplication: finder
        )

        #expect(
            recognizer.process(
                frame: noTouchFrame(timestamp: 1.7),
                hoveredApplication: nil
            ) == .ended(application: finder)
        )
        #expect(!recognizer.isActive)
    }

    @Test
    func twoFingerTouchSequenceTrackerFlagsFreshContactsWithoutLiftFrames() {
        var tracker = TwoFingerTouchSequenceTracker()

        #expect(
            tracker.consume(
                touchFrame(
                    (identifier: 1, position: CGPoint(x: 0.4, y: 0.4)),
                    (identifier: 2, position: CGPoint(x: 0.6, y: 0.4)),
                    timestamp: 0
                )
            ) == .none
        )

        #expect(
            tracker.consume(
                touchFrame(
                    (identifier: 7, position: CGPoint(x: 0.45, y: 0.45)),
                    (identifier: 8, position: CGPoint(x: 0.65, y: 0.45)),
                    timestamp: 0.2
                )
            ) == .restarted(previousIdentifiers: [1, 2], currentIdentifiers: [7, 8])
        )
    }

    @Test
    func twoFingerTouchSequenceTrackerFlagsWhenOneFingerChangesWithoutLift() {
        var tracker = TwoFingerTouchSequenceTracker()

        #expect(
            tracker.consume(
                touchFrame(
                    (identifier: 1, position: CGPoint(x: 0.4, y: 0.4)),
                    (identifier: 2, position: CGPoint(x: 0.6, y: 0.4)),
                    timestamp: 0
                )
            ) == .none
        )

        #expect(
            tracker.consume(
                touchFrame(
                    (identifier: 1, position: CGPoint(x: 0.45, y: 0.45)),
                    (identifier: 8, position: CGPoint(x: 0.65, y: 0.45)),
                    timestamp: 0.2
                )
            ) == .restarted(previousIdentifiers: [1, 2], currentIdentifiers: [1, 8])
        )
    }

    @Test
    func twoFingerTouchSequenceTrackerResetsAfterExplicitLift() {
        var tracker = TwoFingerTouchSequenceTracker()

        _ = tracker.consume(
            touchFrame(
                (identifier: 1, position: CGPoint(x: 0.4, y: 0.4)),
                (identifier: 2, position: CGPoint(x: 0.6, y: 0.4)),
                timestamp: 0
            )
        )

        #expect(
            tracker.consume(
                touchFrame(
                    (identifier: 1, position: CGPoint(x: 0.42, y: 0.42)),
                    timestamp: 0.1
                )
            ) == .none
        )

        #expect(
            tracker.consume(
                touchFrame(
                    (identifier: 7, position: CGPoint(x: 0.45, y: 0.45)),
                    (identifier: 8, position: CGPoint(x: 0.65, y: 0.45)),
                    timestamp: 0.2
                )
            ) == .none
        )
    }

    @Test
    func pendingReleaseGestureCancelsWhenAThirdFingerInterrupts() {
        #expect(
            gestureSessionTouchInterruption(
                touchCount: 3,
                previousTouchCount: 2,
                hasPendingReleaseAction: true,
                hasActiveCornerDrag: false
            ) == .invalidAdditionalTouch
        )
    }

    @Test
    func activeCornerDragCancelsWhenAThirdFingerInterrupts() {
        #expect(
            gestureSessionTouchInterruption(
                touchCount: 3,
                previousTouchCount: 2,
                hasPendingReleaseAction: false,
                hasActiveCornerDrag: true
            ) == .invalidAdditionalTouch
        )
    }

    @Test
    func gestureHoverLookupRequiredWhileEitherRecognizerStillNeedsHoverCapture() {
        #expect(
            gestureHoverLookupRequired(
                gesturesEnabled: true,
                standardRecognizerRequiresHoveredApplication: true,
                cornerDragEnabled: true,
                cornerDragRecognizerRequiresHoveredApplication: false,
                hasActiveCornerDragApplication: false
            )
        )
        #expect(
            gestureHoverLookupRequired(
                gesturesEnabled: true,
                standardRecognizerRequiresHoveredApplication: false,
                cornerDragEnabled: true,
                cornerDragRecognizerRequiresHoveredApplication: true,
                hasActiveCornerDragApplication: false
            )
        )
        #expect(!gestureHoverLookupRequired(
            gesturesEnabled: true,
            standardRecognizerRequiresHoveredApplication: false,
            cornerDragEnabled: true,
            cornerDragRecognizerRequiresHoveredApplication: false,
            hasActiveCornerDragApplication: false
        ))
    }

    @Test
    func gestureHoverLookupSkipsWorkWhenCornerDragSessionIsAlreadyActive() {
        #expect(!gestureHoverLookupRequired(
            gesturesEnabled: true,
            standardRecognizerRequiresHoveredApplication: true,
            cornerDragEnabled: true,
            cornerDragRecognizerRequiresHoveredApplication: true,
            hasActiveCornerDragApplication: true
        ))
        #expect(!gestureHoverLookupRequired(
            gesturesEnabled: false,
            standardRecognizerRequiresHoveredApplication: true,
            cornerDragEnabled: true,
            cornerDragRecognizerRequiresHoveredApplication: true,
            hasActiveCornerDragApplication: false
        ))
    }

    @Test
    func twoFingerReleaseStillExecutesOnLift() {
        #expect(
            gestureSessionTouchInterruption(
                touchCount: 1,
                previousTouchCount: 2,
                hasPendingReleaseAction: true,
                hasActiveCornerDrag: false
            ) == .release
        )
    }

    @MainActor
    @Test
    func multitouchMonitorDeliversZeroTouchFramesWhenCallbackPayloadIsNil() {
        let fixture = MultitouchMonitorFixture()

        fixture.receiveZeroTouchPayload(timestamp: 1.25)
        fixture.receiveZeroTouchPayload(timestamp: 1.5)

        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.count == 1)
        #expect(fixture.deliveredFrames.first?.touches == [])
        #expect(fixture.deliveredFrames.first?.timestamp == 1.25)
    }

    @MainActor
    @Test
    func multitouchMonitorCoalescesBurstCallbacksIntoOneScheduledDrain() {
        let fixture = MultitouchMonitorFixture()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.20, y: 0.30),
            secondPosition: CGPoint(x: 0.40, y: 0.50),
            timestamp: 1.0
        )
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.40, y: 0.50),
            secondPosition: CGPoint(x: 0.60, y: 0.70),
            timestamp: 1.5
        )
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.60, y: 0.70),
            secondPosition: CGPoint(x: 0.80, y: 0.90),
            timestamp: 2.0
        )

        #expect(fixture.scheduledCount == 1)
        #expect(fixture.deliveredFrames.isEmpty)

        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.count == 2)
        #expect(fixture.deliveredFrames.map(\.timestamp) == [1.0, 2.0])
        #expect(fixture.deliveredFrames.first?.touches.count == 2)
        expect(
            fixture.deliveredFrames.first?.touches[0].position ?? .zero,
            approximatelyEquals: CGPoint(x: 0.20, y: 0.30)
        )
        expect(
            fixture.deliveredFrames.first?.touches[1].position ?? .zero,
            approximatelyEquals: CGPoint(x: 0.40, y: 0.50)
        )
        expect(
            fixture.deliveredFrames.last?.touches[0].position ?? .zero,
            approximatelyEquals: CGPoint(x: 0.60, y: 0.70)
        )
        expect(
            fixture.deliveredFrames.last?.touches[1].position ?? .zero,
            approximatelyEquals: CGPoint(x: 0.80, y: 0.90)
        )
    }

    @MainActor
    @Test
    func multitouchMonitorCoalescesSubsequentBurstAfterAnchorDelivered() {
        let fixture = MultitouchMonitorFixture()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.20, y: 0.30),
            secondPosition: CGPoint(x: 0.40, y: 0.50),
            timestamp: 1.0
        )
        fixture.runScheduledFrames()
        #expect(fixture.deliveredFrames.count == 1)

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.30, y: 0.40),
            secondPosition: CGPoint(x: 0.50, y: 0.60),
            timestamp: 1.5
        )
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.60, y: 0.70),
            secondPosition: CGPoint(x: 0.80, y: 0.90),
            timestamp: 2.0
        )
        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.count == 2)
        #expect(fixture.deliveredFrames.last?.timestamp == 2.0)
        expect(
            fixture.deliveredFrames.last?.touches[0].position ?? .zero,
            approximatelyEquals: CGPoint(x: 0.60, y: 0.70)
        )
    }

    @MainActor
    @Test
    func multitouchMonitorPreservesNewRunAnchorAcrossABABurstBeforeDrain() {
        let fixture = MultitouchMonitorFixture()

        // Run A (2F) -> 0F -> Run B (2F_1, 2F_2) all queued before draining starts.
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.10, y: 0.10),
            secondPosition: CGPoint(x: 0.20, y: 0.20),
            timestamp: 1.0
        )
        fixture.receiveZeroTouchPayload(timestamp: 1.1)
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.50, y: 0.50),
            secondPosition: CGPoint(x: 0.60, y: 0.60),
            timestamp: 1.2
        )
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.80, y: 0.80),
            secondPosition: CGPoint(x: 0.90, y: 0.90),
            timestamp: 1.3
        )
        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.map(\.timestamp) == [1.0, 1.1, 1.2, 1.3])
    }

    @Test
    func titleBarCornerDragRecognizerRearmsOnEarlyDriftWithoutHoveredApplication() {
        var recognizer = TitleBarCornerDragRecognizer()
        let finder = target(dockItemName: "Finder")

        _ = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.4, y: 0.4),
                CGPoint(x: 0.55, y: 0.4),
                timestamp: 0
            ),
            hoveredApplication: finder
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.46, y: 0.4),
                    CGPoint(x: 0.61, y: 0.4),
                    timestamp: 0.1
                ),
                hoveredApplication: nil
            ) == nil
        )

        #expect(
            recognizer.process(
                frame: twoFingerFrame(
                    CGPoint(x: 0.462, y: 0.4),
                    CGPoint(x: 0.612, y: 0.4),
                    timestamp: 1.2
                ),
                hoveredApplication: nil
            ) == nil
        )

        let event = recognizer.process(
            frame: twoFingerFrame(
                CGPoint(x: 0.462, y: 0.4),
                CGPoint(x: 0.612, y: 0.4),
                timestamp: 1.65
            ),
            hoveredApplication: nil
        )
        guard case .began(let application, _, _) = event else {
            Issue.record("Expected corner drag to keep original target when rearming with nil hoveredApplication")
            return
        }
        #expect(application == finder)
    }

    @MainActor
    @Test
    func multitouchMonitorPreservesReleaseTransitionBeforeImmediateRetrigger() {
        let fixture = MultitouchMonitorFixture()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.20, y: 0.30),
            secondPosition: CGPoint(x: 0.40, y: 0.50),
            timestamp: 1.0
        )
        fixture.receiveZeroTouchPayload(timestamp: 1.1)
        fixture.receiveTwoFingerPayload(
            firstIdentifier: 7,
            firstPosition: CGPoint(x: 0.60, y: 0.70),
            secondIdentifier: 8,
            secondPosition: CGPoint(x: 0.80, y: 0.90),
            timestamp: 1.2
        )

        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.count == 3)
        #expect(fixture.deliveredFrames.map(\.touches.count) == [2, 0, 2])
        #expect(fixture.deliveredFrames.map(\.timestamp) == [1.0, 1.1, 1.2])
    }

    @MainActor
    @Test
    func multitouchMonitorPreservesAdditionalTouchCancellationBeforeRelease() {
        let fixture = MultitouchMonitorFixture()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.20, y: 0.30),
            secondPosition: CGPoint(x: 0.40, y: 0.50),
            timestamp: 1.0
        )
        fixture.receiveThreeFingerPayload(timestamp: 1.1)
        fixture.receiveZeroTouchPayload(timestamp: 1.2)

        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.count == 3)
        #expect(fixture.deliveredFrames.map(\.touches.count) == [2, 3, 0])
        #expect(fixture.deliveredFrames.map(\.timestamp) == [1.0, 1.1, 1.2])
    }

    @MainActor
    @Test
    func multitouchDeviceRestartCoordinatorCoalescesDeviceChanges() async {
        let observer = FakeMultitouchDeviceObserver()
        let coordinator = MultitouchDeviceRestartCoordinator(observer: observer)
        let restartGate = RestartGate()
        var restartCount = 0

        coordinator.start(
            shouldRestart: { restartGate.isEnabled },
            restart: { restartCount += 1 }
        )

        observer.emitDeviceConfigurationChanged()
        observer.emitDeviceConfigurationChanged()
        await Task.yield()
        await Task.yield()

        #expect(observer.startCount == 1)
        #expect(restartCount == 1)

        restartGate.isEnabled = false
        observer.emitDeviceConfigurationChanged()
        await Task.yield()
        await Task.yield()

        #expect(restartCount == 1)

        coordinator.stop()
        observer.emitDeviceConfigurationChanged()
        await Task.yield()
        await Task.yield()

        #expect(observer.stopCount == 1)
        #expect(restartCount == 1)
    }

    @MainActor
    @Test
    func multitouchDeviceRestartCoordinatorCancelsPendingRestartOnStop() async {
        let observer = FakeMultitouchDeviceObserver()
        let coordinator = MultitouchDeviceRestartCoordinator(observer: observer)
        var restartCount = 0

        coordinator.start(
            shouldRestart: { true },
            restart: { restartCount += 1 }
        )

        observer.emitDeviceConfigurationChanged()
        coordinator.stop()
        await Task.yield()
        await Task.yield()

        #expect(observer.stopCount == 1)
        #expect(restartCount == 0)
    }

    private final class SendableCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0

        func increment() {
            lock.lock()
            storage += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    @MainActor
    @Test
    func multitouchMonitorCleansBackendAfterFailedStart() {
        var capturedContext: UnsafeMutableRawPointer?
        let stopCount = SendableCounter()
        let monitor = MultitouchInputMonitor(
            scheduleDrain: { _ in },
            startMonitoring: { context in
                capturedContext = context
                return false
            },
            stopMonitoring: {
                stopCount.increment()
            }
        )

        monitor.startIfAvailable()

        #expect(capturedContext != nil)
        #expect(!monitor.isMonitoringActive)
        #expect(stopCount.value == 1)
    }

    @MainActor
    @Test
    func multitouchMonitorStopsBackendAfterSuccessfulStart() {
        let stopCount = SendableCounter()
        let monitor = MultitouchInputMonitor(
            scheduleDrain: { _ in },
            startMonitoring: { _ in true },
            stopMonitoring: {
                stopCount.increment()
            }
        )

        monitor.startIfAvailable()
        monitor.stop()

        #expect(!monitor.isMonitoringActive)
        #expect(stopCount.value == 1)
    }

    @MainActor
    @Test
    func multitouchMonitorDropsPendingFramesAfterStop() {
        let fixture = MultitouchMonitorFixture()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.15, y: 0.25),
            secondPosition: CGPoint(x: 0.35, y: 0.45),
            timestamp: 3.0
        )

        #expect(fixture.scheduledCount == 1)

        fixture.stop()
        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.isEmpty)
    }

    @MainActor
    @Test
    func multitouchMonitorDropsFramesDeliveredAfterStop() {
        // Regression: stop() flips monitoring off so any drain that runs
        // afterwards (e.g. an in-flight callback scheduled before teardown)
        // must not deliver, even though the handler is left intact. This guards
        // the stop/drain race via the isMonitoring gate in drainPendingFrames.
        let fixture = MultitouchMonitorFixture()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.15, y: 0.25),
            secondPosition: CGPoint(x: 0.35, y: 0.45),
            timestamp: 1.0
        )

        fixture.stop()

        // A frame arriving after stop() (simulating an in-flight callback)
        // should still enqueue a drain, but the drain must deliver nothing.
        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.20, y: 0.30),
            secondPosition: CGPoint(x: 0.40, y: 0.50),
            timestamp: 2.0
        )
        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.isEmpty)
    }

    @MainActor
    @Test
    func multitouchMonitorResumesDeliveryAfterRestart() {
        // Regression: the restart paths (workspace wake, device change, watchdog
        // recovery) call stop() then startIfAvailable() while reusing the same
        // controller-owned handler. Frame delivery must resume after the
        // restart; previously stop() nilled the handler, leaving monitoring
        // "active" but silently dropping every frame until process relaunch.
        let fixture = MultitouchMonitorFixture()

        fixture.stop()
        fixture.start()

        fixture.receiveTwoFingerPayload(
            firstPosition: CGPoint(x: 0.15, y: 0.25),
            secondPosition: CGPoint(x: 0.35, y: 0.45),
            timestamp: 1.0
        )
        fixture.runScheduledFrames()

        #expect(fixture.deliveredFrames.count == 1)
        #expect(fixture.deliveredFrames.first?.timestamp == 1.0)
        #expect(fixture.deliveredFrames.first?.touches.count == 2)
    }

    @MainActor
    @Test
    func multitouchMonitorRestartsAfterStop() {
        // Regression: a start→stop→start cycle must restore monitoring without
        // crashing and without crashing on dealloc of the retained callback
        // context. Exercises the passRetained/release lifecycle added to fix
        // the use-after-free on in-flight callbacks.
        var startCount = 0
        let stopCount = SendableCounter()
        let monitor = MultitouchInputMonitor(
            scheduleDrain: { _ in },
            startMonitoring: { _ in
                startCount += 1
                return true
            },
            stopMonitoring: {
                stopCount.increment()
            }
        )

        monitor.startIfAvailable()
        #expect(monitor.isMonitoringActive)
        #expect(startCount == 1)

        monitor.stop()
        #expect(!monitor.isMonitoringActive)
        #expect(stopCount.value == 1)

        // Restart must re-arm without re-retaining (the context retain is
        // established once and released only at deinit).
        monitor.startIfAvailable()
        #expect(monitor.isMonitoringActive)
        #expect(startCount == 2)

        monitor.stop()
        #expect(stopCount.value == 2)
    }

    @MainActor
    @Test
    func multitouchMonitorFiltersNonContactStatesAndNonFiniteCoordinates() {
        var deliveredFrames: [TrackpadTouchFrame] = []
        let monitor = MultitouchInputMonitor(
            scheduleDrain: { operation in
                MainActor.assumeIsolated { operation() }
            },
            startMonitoring: { _ in true },
            stopMonitoring: {}
        )
        monitor.onFrame = { deliveredFrames.append($0) }
        monitor.startIfAvailable()

        let entries: [(id: Int32, state: Int32, x: Float, y: Float)] = [
            (1, 0, 0.2, 0.2),          // notTracking
            (2, 1, 0.2, 0.2),          // startInRange
            (3, 2, 0.2, 0.2),          // hoverInRange
            (4, 3, 0.3, 0.4),          // makeTouch (keep)
            (5, 4, 0.5, 0.6),          // touching (keep)
            (6, 5, 0.2, 0.2),          // breakTouch
            (7, 6, 0.2, 0.2),          // lingerInRange
            (8, 7, 0.2, 0.2),          // outOfRange
            (9, 4, .nan, 0.5),         // non-finite x
            (10, 4, 0.5, .infinity),   // non-finite y
        ]
        withUnsafeTemporaryAllocation(of: SwooshyMTFinger.self, capacity: entries.count) { buffer in
            buffer.initialize(repeating: SwooshyMTFinger())
            for (index, entry) in entries.enumerated() {
                buffer[index].identifier = entry.id
                buffer[index].state = entry.state
                buffer[index].normalized.position = SwooshyMTPoint(x: entry.x, y: entry.y)
            }
            monitor.receiveCallbackPayload(
                fingers: buffer.baseAddress,
                fingerCount: entries.count,
                timestamp: 1.0,
                deviceID: 1
            )
        }

        monitor.stop()
        #expect(deliveredFrames.count == 1)
        #expect(deliveredFrames[0].touches.map(\.identifier) == [4, 5])
    }

    @MainActor
    @Test
    func multitouchMonitorIsolatesConcurrentDevicesUntilRelease() {
        var deliveredFrames: [TrackpadTouchFrame] = []
        let monitor = MultitouchInputMonitor(
            scheduleDrain: { operation in
                MainActor.assumeIsolated { operation() }
            },
            startMonitoring: { _ in true },
            stopMonitoring: {}
        )
        monitor.onFrame = { deliveredFrames.append($0) }
        monitor.startIfAvailable()

        func sendTouch(deviceID: UInt, id: Int32, timestamp: Double) {
            withUnsafeTemporaryAllocation(of: SwooshyMTFinger.self, capacity: 1) { buffer in
                buffer.initialize(repeating: SwooshyMTFinger())
                buffer[0].identifier = id
                buffer[0].state = 4
                buffer[0].normalized.position = SwooshyMTPoint(x: 0.5, y: 0.5)
                monitor.receiveCallbackPayload(
                    fingers: buffer.baseAddress,
                    fingerCount: 1,
                    timestamp: timestamp,
                    deviceID: deviceID
                )
            }
        }

        // Device 1 starts touching.
        sendTouch(deviceID: 1, id: 10, timestamp: 1.0)
        // Device 2 sends both idle and active frames; both must be ignored.
        monitor.receiveCallbackPayload(fingers: nil, fingerCount: 0, timestamp: 1.1, deviceID: 2)
        sendTouch(deviceID: 2, id: 20, timestamp: 1.2)
        #expect(deliveredFrames.count == 1)
        #expect(deliveredFrames[0].touches.map(\.identifier) == [10])

        // Device 1 releases; Device 2 may now take over.
        monitor.receiveCallbackPayload(fingers: nil, fingerCount: 0, timestamp: 1.3, deviceID: 1)
        sendTouch(deviceID: 2, id: 20, timestamp: 1.4)
        monitor.stop()

        #expect(deliveredFrames.count == 3)
        #expect(deliveredFrames[1].touches.isEmpty)
        #expect(deliveredFrames[2].touches.map(\.identifier) == [20])
    }
}
