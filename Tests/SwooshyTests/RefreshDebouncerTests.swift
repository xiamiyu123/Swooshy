import Foundation
import Testing
@testable import Swooshy

@MainActor
private final class RefreshDebouncerProbe {
    var count = 0

    func record(_ value: Int = 1) {
        count += value
    }
}

private final class ManualSleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var expectedCount = 0

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return continuations.count
    }

    func sleep(_ nanoseconds: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.register(id: id, continuation: continuation)
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    private func register(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        continuations[id] = continuation
        let shouldSignal = continuations.count >= expectedCount && !waiters.isEmpty
        let waitersToResume = shouldSignal ? waiters : []
        if shouldSignal {
            waiters = []
        }
        lock.unlock()
        for waiter in waitersToResume {
            waiter.resume()
        }
    }

    private func cancel(id: UUID) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func waitForPending(count: Int) async {
        await withCheckedContinuation { waiter in
            lock.lock()
            if continuations.count >= count {
                lock.unlock()
                waiter.resume()
                return
            }
            expectedCount = count
            waiters.append(waiter)
            lock.unlock()
        }
    }

    func releaseAll() {
        lock.lock()
        let toResume = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in toResume {
            continuation.resume()
        }
    }
}

@MainActor
struct RefreshDebouncerTests {
    @Test
    func coalescesRequestsForSameKey() async {
        let gate = ManualSleepGate()
        let debouncer = RefreshDebouncer<String>(
            delayNanoseconds: 1_000_000,
            sleep: { try await gate.sleep($0) }
        )
        let probe = RefreshDebouncerProbe()

        debouncer.schedule(key: "application") {
            probe.record()
        }
        debouncer.schedule(key: "application") {
            probe.record(100)
        }

        #expect(debouncer.scheduledCount == 1)
        await gate.waitForPending(count: 1)
        gate.releaseAll()
        await yieldForPendingMainActorWork()

        #expect(probe.count == 1)
        #expect(debouncer.scheduledCount == 0)
    }

    @Test
    func runsIndependentKeysSeparately() async {
        let gate = ManualSleepGate()
        let debouncer = RefreshDebouncer<String>(
            delayNanoseconds: 1_000_000,
            sleep: { try await gate.sleep($0) }
        )
        let probe = RefreshDebouncerProbe()

        debouncer.schedule(key: "application") {
            probe.record()
        }
        debouncer.schedule(key: "workspace") {
            probe.record(10)
        }

        #expect(debouncer.scheduledCount == 2)
        await gate.waitForPending(count: 2)
        gate.releaseAll()
        await yieldForPendingMainActorWork()

        #expect(probe.count == 11)
        #expect(debouncer.scheduledCount == 0)
    }

    @Test
    func cancelPreventsScheduledAction() async {
        let gate = ManualSleepGate()
        let debouncer = RefreshDebouncer<String>(
            delayNanoseconds: 1_000_000,
            sleep: { try await gate.sleep($0) }
        )
        let probe = RefreshDebouncerProbe()

        debouncer.schedule(key: "application") {
            probe.record()
        }
        await gate.waitForPending(count: 1)
        debouncer.cancel(key: "application")

        #expect(debouncer.scheduledCount == 0)
        gate.releaseAll()
        await yieldForPendingMainActorWork()

        #expect(probe.count == 0)
    }
}
