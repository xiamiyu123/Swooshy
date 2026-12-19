import CMultitouchShim
import CoreGraphics
import Foundation

protocol MultitouchMonitoring: AnyObject {
    var onFrame: ((TrackpadTouchFrame) -> Void)? { get set }
    var isMonitoringActive: Bool { get }

    func startIfAvailable()
    func stop()
}

final class MultitouchInputMonitor: MultitouchMonitoring, @unchecked Sendable {
    // `onFrame` and `isMonitoring` are guarded by `stateLock` because the C
    // multitouch callback runs on a private MultitouchSupport thread and the
    // rest of the API is driven from `@MainActor`.
    var onFrame: ((TrackpadTouchFrame) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return onFrameHandler
        }
        set {
            stateLock.lock()
            onFrameHandler = newValue
            stateLock.unlock()
        }
    }

    fileprivate final class CallbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var monitor: MultitouchInputMonitor?

        init(monitor: MultitouchInputMonitor) {
            self.monitor = monitor
        }

        func clear() {
            lock.lock()
            monitor = nil
            lock.unlock()
        }

        func currentMonitor() -> MultitouchInputMonitor? {
            lock.lock()
            defer { lock.unlock() }
            return monitor
        }
    }

    private struct UncheckedSendablePointer: @unchecked Sendable {
        let pointer: UnsafeMutableRawPointer
    }

    private let frameDeliveryCoalescer = FrameDeliveryCoalescer()
    private let scheduleDrain: (@escaping @MainActor () -> Void) -> Void
    private let startMonitoring: (UnsafeMutableRawPointer) -> Bool
    private let stopMonitoring: @Sendable () -> Void
    private let stateLock = NSLock()
    private let deviceLock = NSLock()
    private var activeDeviceID: UInt?
    private var callbackContext: UnsafeMutableRawPointer?
    private var isMonitoring = false
    private var onFrameHandler: ((TrackpadTouchFrame) -> Void)?

    init(
        scheduleDrain: @escaping (@escaping @MainActor () -> Void) -> Void = { operation in
            Task { @MainActor in
                operation()
            }
        },
        startMonitoring: @escaping (UnsafeMutableRawPointer) -> Bool = { context in
            SwooshyMTStartMonitoring(multitouchCallback, context)
        },
        stopMonitoring: @escaping @Sendable () -> Void = {
            SwooshyMTStopMonitoring()
        }
    ) {
        self.scheduleDrain = scheduleDrain
        self.startMonitoring = startMonitoring
        self.stopMonitoring = stopMonitoring
    }

    deinit {
        stateLock.lock()
        let wasMonitoring = isMonitoring
        let context = callbackContext
        isMonitoring = false
        callbackContext = nil
        onFrameHandler = nil
        stateLock.unlock()

        guard wasMonitoring || context != nil else { return }

        let stopMonitoring = self.stopMonitoring
        if Thread.isMainThread {
            if let context {
                let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                box.clear()
            }
            if wasMonitoring {
                stopMonitoring()
            }
            if let context {
                Unmanaged<CallbackBox>.fromOpaque(context).release()
            }
        } else {
            assertionFailure("MultitouchInputMonitor deallocated off the main thread without stop()")
            let boxedContext = context.map(UncheckedSendablePointer.init(pointer:))
            DispatchQueue.main.async {
                if let pointer = boxedContext?.pointer {
                    let box = Unmanaged<CallbackBox>.fromOpaque(pointer).takeUnretainedValue()
                    box.clear()
                }
                if wasMonitoring {
                    stopMonitoring()
                }
                if let pointer = boxedContext?.pointer {
                    Unmanaged<CallbackBox>.fromOpaque(pointer).release()
                }
            }
        }
    }

    var isMonitoringActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isMonitoring
    }

    func startIfAvailable() {
        stateLock.lock()
        guard !isMonitoring else {
            stateLock.unlock()
            return
        }

        deviceLock.lock()
        activeDeviceID = nil
        deviceLock.unlock()
        frameDeliveryCoalescer.reset()

        let context = Unmanaged.passRetained(CallbackBox(monitor: self)).toOpaque()
        let didStart = startMonitoring(context)
        isMonitoring = didStart
        if didStart {
            callbackContext = context
        } else {
            let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
            box.clear()
            stopMonitoring()
            Unmanaged<CallbackBox>.fromOpaque(context).release()
            callbackContext = nil
        }
        stateLock.unlock()

        if didStart {
            DebugLog.info(DebugLog.dock, "MultitouchSupport monitoring active")
        } else {
            DebugLog.error(DebugLog.dock, "MultitouchSupport monitoring unavailable")
        }
    }

    func stop() {
        stateLock.lock()
        let wasMonitoring = isMonitoring
        isMonitoring = false
        // Reset the coalescer so any drain scheduled before this point becomes a
        // no-op (it finds an empty queue). The frame handler is intentionally
        // left intact: `stop()` is reused by restart paths (workspace wake,
        // device change, watchdog recovery) that immediately call
        // `startIfAvailable()` again, and clearing the handler here would leave
        // monitoring "active" but silently dropping every frame until the next
        // process launch. The handler's lifetime is owned by the controller,
        // which nils it in `shutdown()` before the final `stop()`.
        deviceLock.lock()
        activeDeviceID = nil
        deviceLock.unlock()
        frameDeliveryCoalescer.reset()
        if let context = callbackContext {
            let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
            box.clear()
            if wasMonitoring {
                stopMonitoring()
            }
            Unmanaged<CallbackBox>.fromOpaque(context).release()
            callbackContext = nil
        } else if wasMonitoring {
            stopMonitoring()
        }
        frameDeliveryCoalescer.reset()
        stateLock.unlock()

        DebugLog.info(DebugLog.dock, "MultitouchSupport monitoring stopped")
    }

    func receiveCallbackPayload(
        fingers: UnsafePointer<SwooshyMTFinger>?,
        fingerCount: Int,
        timestamp: Double,
        deviceID: UInt = 0
    ) {
        guard fingerCount > 0 else {
            deliverTouchesFrame([], timestamp: timestamp, deviceID: deviceID)
            return
        }

        guard let fingers else {
            DebugLog.error(
                DebugLog.dock,
                "Multitouch callback dropped a non-zero finger payload because the finger buffer was nil"
            )
            return
        }

        receive(
            fingers: fingers,
            fingerCount: fingerCount,
            timestamp: timestamp,
            deviceID: deviceID
        )
    }

    fileprivate func receive(
        fingers: UnsafePointer<SwooshyMTFinger>,
        fingerCount: Int,
        timestamp: Double,
        deviceID: UInt
    ) {
        let buffer = UnsafeBufferPointer(start: fingers, count: fingerCount)
        let touches: [TrackpadTouchSample] = buffer.compactMap { finger in
            guard finger.state == 3 || finger.state == 4 else {
                return nil
            }
            let x = finger.normalized.position.x
            let y = finger.normalized.position.y
            guard x.isFinite, y.isFinite else {
                return nil
            }
            return TrackpadTouchSample(
                identifier: Int(finger.identifier),
                position: CGPoint(x: CGFloat(x), y: CGFloat(y))
            )
        }

        deliverTouchesFrame(touches, timestamp: timestamp, deviceID: deviceID)
    }

    private func deliverTouchesFrame(
        _ touches: [TrackpadTouchSample],
        timestamp: Double,
        deviceID: UInt
    ) {
        deviceLock.lock()
        if let active = activeDeviceID, active != deviceID {
            deviceLock.unlock()
            return
        }
        if touches.isEmpty {
            if activeDeviceID == deviceID {
                activeDeviceID = nil
            }
        } else {
            activeDeviceID = deviceID
        }
        deviceLock.unlock()

        enqueueForDelivery(
            TrackpadTouchFrame(
                touches: touches,
                timestamp: timestamp
            )
        )
    }

    private func enqueueForDelivery(_ frame: TrackpadTouchFrame) {
        guard frameDeliveryCoalescer.enqueue(frame) == .scheduleDrain else {
            return
        }

        scheduleDrain { [weak self] in
            self?.drainPendingFrames()
        }
    }

    @MainActor
    private func drainPendingFrames() {
        // Check `isMonitoring` and snapshot `onFrameHandler` on each frame so a
        // mid-drain `stop()` or `shutdown()` stops delivery immediately, while a
        // restart (`stop()` → `startIfAvailable()`) restores delivery without
        // the controller having to re-assign `onFrame`.
        while let frame = frameDeliveryCoalescer.nextFrameForDrain() {
            stateLock.lock()
            let stillActive = isMonitoring
            let activeHandler = stillActive ? onFrameHandler : nil
            stateLock.unlock()
            guard stillActive else { break }
            activeHandler?(frame)
        }
    }
}

private final class FrameDeliveryCoalescer {
    enum EnqueueResult {
        case ignored
        case queued
        case scheduleDrain
    }

    private struct QueuedEntry {
        let frame: TrackpadTouchFrame
        let runID: UInt64
    }

    private let lock = NSLock()
    private var queuedFrames: [QueuedEntry] = []
    private var drainScheduled = false
    private var lastQueuedFingerCount = -1
    private var currentRunID: UInt64 = 0
    private var deliveredAnchorForCurrentRun = false

    func enqueue(_ frame: TrackpadTouchFrame) -> EnqueueResult {
        lock.lock()
        defer { lock.unlock() }

        if frame.touches.isEmpty, lastQueuedFingerCount == 0 {
            return .ignored
        }

        let fingerCount = frame.touches.count
        if fingerCount != lastQueuedFingerCount {
            currentRunID &+= 1
            deliveredAnchorForCurrentRun = false
        }
        lastQueuedFingerCount = fingerCount

        if
            let lastIndex = queuedFrames.indices.last,
            queuedFrames[lastIndex].runID == currentRunID
        {
            // Keep the first (anchor) frame of each touch-count run intact until
            // it has been drained so gesture recognizers don't lose initial contact.
            if lastIndex > 0, queuedFrames[lastIndex - 1].runID == currentRunID {
                queuedFrames[lastIndex] = QueuedEntry(frame: frame, runID: currentRunID)
            } else if !deliveredAnchorForCurrentRun {
                queuedFrames.append(QueuedEntry(frame: frame, runID: currentRunID))
            } else {
                queuedFrames[lastIndex] = QueuedEntry(frame: frame, runID: currentRunID)
            }
        } else {
            queuedFrames.append(QueuedEntry(frame: frame, runID: currentRunID))
        }

        guard !drainScheduled else {
            return .queued
        }

        drainScheduled = true
        return .scheduleDrain
    }

    func nextFrameForDrain() -> TrackpadTouchFrame? {
        lock.lock()
        defer { lock.unlock() }

        if !queuedFrames.isEmpty {
            let entry = queuedFrames.removeFirst()
            if entry.runID == currentRunID {
                deliveredAnchorForCurrentRun = true
            }
            return entry.frame
        }

        drainScheduled = false
        return nil
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }

        queuedFrames = []
        drainScheduled = false
        lastQueuedFingerCount = -1
        currentRunID = 0
        deliveredAnchorForCurrentRun = false
    }
}

private func multitouchCallback(
    _ device: UnsafeMutableRawPointer?,
    _ data: UnsafePointer<SwooshyMTFinger>?,
    _ fingerCount: Int32,
    _ timestamp: Double,
    _ frame: Int32,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let box = Unmanaged<MultitouchInputMonitor.CallbackBox>.fromOpaque(context).takeUnretainedValue()
    guard let monitor = box.currentMonitor() else { return }
    monitor.receiveCallbackPayload(
        fingers: data,
        fingerCount: Int(fingerCount),
        timestamp: timestamp,
        deviceID: device.map { UInt(bitPattern: $0) } ?? 0
    )
}
