import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import Swooshy

@MainActor
struct MinimizedDockLedgerTests {
    private final class FakeDockBindingStore: DockMinimizedWindowBindingManaging {
        var orderedIdentities: [WindowIdentity]
        var snapshotsByIdentity: [WindowIdentity: WindowRecordSnapshot]

        init(eligibleSnapshots: [WindowRecordSnapshot]) {
            self.orderedIdentities = eligibleSnapshots.map(\.identity)
            self.snapshotsByIdentity = Dictionary(
                uniqueKeysWithValues: eligibleSnapshots.map { ($0.identity, $0) }
            )
        }

        func minimizedWindowSnapshotsEligibleForDockBinding() -> [WindowRecordSnapshot] {
            WindowRegistry.minimizedWindowSnapshotsEligibleForDockBinding(
                orderedIdentities.compactMap { snapshotsByIdentity[$0] }
            )
        }

        func unboundMinimizedWindowSnapshots() -> [WindowRecordSnapshot] {
            orderedIdentities
                .compactMap { snapshotsByIdentity[$0] }
                .filter { $0.isMinimized && $0.boundDockMinimizedHandle == nil }
        }

        func bindDockMinimizedHandle(_ handle: DockMinimizedItemHandle, to windowIdentity: WindowIdentity) {
            guard let snapshot = snapshotsByIdentity[windowIdentity] else {
                return
            }

            snapshotsByIdentity[windowIdentity] = snapshot.withBoundDockMinimizedHandle(handle)
        }

        func unbindDockMinimizedHandle(_ handle: DockMinimizedItemHandle) {
            for (identity, snapshot) in snapshotsByIdentity where snapshot.boundDockMinimizedHandle == handle {
                snapshotsByIdentity[identity] = snapshot.withBoundDockMinimizedHandle(nil)
            }
        }

        func windowSnapshot(for identity: WindowIdentity) -> WindowRecordSnapshot? {
            snapshotsByIdentity[identity]
        }
    }

    private func appIdentity(
        name: String,
        processIdentifier: pid_t
    ) -> AppIdentity {
        AppIdentity(
            bundleURL: URL(fileURLWithPath: "/Applications/\(name).app"),
            bundleIdentifier: "com.example.\(name.lowercased())",
            processIdentifier: processIdentifier,
            localizedName: name
        )!
    }

    private func snapshot(
        name: String,
        title: String? = nil,
        processIdentifier: pid_t,
        windowIdentity: WindowIdentity,
        lastMinimizedAt: Date?
    ) -> WindowRecordSnapshot {
        WindowRecordSnapshot(
            identity: windowIdentity,
            appIdentity: appIdentity(name: name, processIdentifier: processIdentifier),
            ownerProcessIdentifier: processIdentifier,
            title: title ?? name,
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            isMinimized: true,
            isFocused: false,
            isMain: false,
            isFullScreen: false,
            lastMinimizedAt: lastMinimizedAt,
            boundDockMinimizedHandle: nil
        )
    }

    private func dockItem(
        processIdentifier: pid_t,
        title: String? = nil
    ) -> MinimizedDockLedger.SnapshotItem {
        let element = AXAttributeReader.applicationElement(for: processIdentifier)
        return MinimizedDockLedger.SnapshotItem(
            token: DockElementToken(dockItemElement: element),
            element: element,
            frame: CGRect(x: CGFloat(processIdentifier), y: 0, width: 32, height: 32),
            title: title
        )
    }

    @Test
    func bindsNewDockItemsToObservedMinimizedWindowsInChronologicalOrder() throws {
        let ledger = MinimizedDockLedger()
        let firstWindow = WindowIdentity()
        let secondWindow = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "Finder",
                    processIdentifier: 100,
                    windowIdentity: firstWindow,
                    lastMinimizedAt: minimizedAt(10)
                ),
                snapshot(
                    name: "Safari",
                    processIdentifier: 101,
                    windowIdentity: secondWindow,
                    lastMinimizedAt: minimizedAt(11)
                ),
            ]
        )

        let firstItem = dockItem(processIdentifier: 700)
        let secondItem = dockItem(processIdentifier: 701)
        ledger.reconcile(with: [firstItem, secondItem], registry: store)

        let firstHandle = try #require(ledger.handle(for: firstItem.token))
        let secondHandle = try #require(ledger.handle(for: secondItem.token))

        let firstTarget = try #require(ledger.target(for: firstHandle, registry: store))
        let secondTarget = try #require(ledger.target(for: secondHandle, registry: store))

        expectWindowTarget(firstTarget, identity: firstWindow, handle: firstHandle)
        expectWindowTarget(secondTarget, identity: secondWindow, handle: secondHandle)
    }

    @Test
    func bindOrderUsesStableWindowIdentityWhenMinimizedTimesTie() throws {
        let ledger = MinimizedDockLedger()
        let earlierStableIdentity = WindowIdentity(
            rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let laterStableIdentity = WindowIdentity(
            rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        )
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "Second",
                    processIdentifier: 101,
                    windowIdentity: laterStableIdentity,
                    lastMinimizedAt: minimizedAt(10)
                ),
                snapshot(
                    name: "First",
                    processIdentifier: 100,
                    windowIdentity: earlierStableIdentity,
                    lastMinimizedAt: minimizedAt(10)
                ),
            ]
        )

        let firstItem = dockItem(processIdentifier: 700)
        let secondItem = dockItem(processIdentifier: 701)
        ledger.reconcile(with: [firstItem, secondItem], registry: store)

        let firstHandle = try #require(ledger.handle(for: firstItem.token))
        let secondHandle = try #require(ledger.handle(for: secondItem.token))
        let firstTarget = try #require(ledger.target(for: firstHandle, registry: store))
        let secondTarget = try #require(ledger.target(for: secondHandle, registry: store))

        expectWindowTarget(firstTarget, identity: earlierStableIdentity, handle: firstHandle)
        expectWindowTarget(secondTarget, identity: laterStableIdentity, handle: secondHandle)
    }

    @Test
    func leavesStartupDockItemsUnresolvedWithoutObservedWindowBinding() throws {
        let ledger = MinimizedDockLedger()
        let store = FakeDockBindingStore(eligibleSnapshots: [])
        let item = dockItem(processIdentifier: 800)

        ledger.reconcile(with: [item], registry: store)

        let handle = try #require(ledger.handle(for: item.token))
        #expect(ledger.target(for: handle, registry: store) == .unresolvedDockMinimizedItem(handle))
    }

    @Test
    func removedDockItemsUnbindResolvedWindows() throws {
        let ledger = MinimizedDockLedger()
        let windowIdentity = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "Ghostty",
                    processIdentifier: 102,
                    windowIdentity: windowIdentity,
                    lastMinimizedAt: minimizedAt(20)
                ),
            ]
        )
        let item = dockItem(processIdentifier: 900)

        ledger.reconcile(with: [item], registry: store)
        let handle = try #require(ledger.handle(for: item.token))
        #expect(store.windowSnapshot(for: windowIdentity)?.boundDockMinimizedHandle == handle)

        ledger.reconcile(with: [], registry: store)

        #expect(store.windowSnapshot(for: windowIdentity)?.boundDockMinimizedHandle == nil)
    }

    @Test
    func resolvesStartupMinimizedDockItemsByUniqueTitleOrEmptyTitleAppName() throws {
        let ledger = MinimizedDockLedger()
        let titledWindow = WindowIdentity()
        let untitledSettingsWindow = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "magpie",
                    title: "magpie",
                    processIdentifier: 100,
                    windowIdentity: titledWindow,
                    lastMinimizedAt: nil
                ),
                snapshot(
                    name: "系统设置",
                    title: "",
                    processIdentifier: 101,
                    windowIdentity: untitledSettingsWindow,
                    lastMinimizedAt: nil
                ),
            ]
        )

        let magpieItem = dockItem(processIdentifier: 700, title: "magpie")
        let settingsItem = dockItem(processIdentifier: 701, title: "系统设置")
        ledger.reconcile(with: [magpieItem, settingsItem], registry: store)

        let magpieHandle = try #require(ledger.handle(for: magpieItem.token))
        let settingsHandle = try #require(ledger.handle(for: settingsItem.token))
        expectWindowTarget(
            try #require(ledger.target(for: magpieHandle, registry: store)),
            identity: titledWindow,
            handle: magpieHandle
        )
        expectWindowTarget(
            try #require(ledger.target(for: settingsHandle, registry: store)),
            identity: untitledSettingsWindow,
            handle: settingsHandle
        )
    }

    @Test
    func keepsAmbiguousStartupMinimizedDockItemsUnresolved() throws {
        let ledger = MinimizedDockLedger()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "Notes",
                    title: "Untitled",
                    processIdentifier: 100,
                    windowIdentity: WindowIdentity(),
                    lastMinimizedAt: nil
                ),
                snapshot(
                    name: "Notes",
                    title: "Untitled",
                    processIdentifier: 100,
                    windowIdentity: WindowIdentity(),
                    lastMinimizedAt: nil
                ),
            ]
        )

        let item = dockItem(processIdentifier: 700, title: "Untitled")
        ledger.reconcile(with: [item], registry: store)

        let handle = try #require(ledger.handle(for: item.token))
        #expect(ledger.target(for: handle, registry: store) == .unresolvedDockMinimizedItem(handle))
    }

    @Test
    func retriesBindingUnresolvedDockItemOnSubsequentReconcile() throws {
        let ledger = MinimizedDockLedger()
        let store = FakeDockBindingStore(eligibleSnapshots: [])
        let item = dockItem(processIdentifier: 800, title: "ReproWindow")

        ledger.reconcile(with: [item], registry: store)
        let handle = try #require(ledger.handle(for: item.token))
        #expect(ledger.target(for: handle, registry: store) == .unresolvedDockMinimizedItem(handle))

        let windowIdentity = WindowIdentity()
        let appearedSnapshot = snapshot(
            name: "ReproWindow",
            title: "ReproWindow",
            processIdentifier: 200,
            windowIdentity: windowIdentity,
            lastMinimizedAt: minimizedAt(30)
        )
        store.orderedIdentities.append(windowIdentity)
        store.snapshotsByIdentity[windowIdentity] = appearedSnapshot

        ledger.reconcile(with: [item], registry: store)
        expectWindowTarget(
            try #require(ledger.target(for: handle, registry: store)),
            identity: windowIdentity,
            handle: handle
        )
    }

    @Test
    func passOneTitleMatchingPreventsEarlierItemFromStealingObservedWindow() throws {
        let ledger = MinimizedDockLedger()
        let windowB = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "AppB",
                    title: "UniqueDocB",
                    processIdentifier: 200,
                    windowIdentity: windowB,
                    lastMinimizedAt: minimizedAt(50)
                ),
            ]
        )

        let earlierUntitled = dockItem(processIdentifier: 700, title: "OldStartupItem")
        let laterMatching = dockItem(processIdentifier: 701, title: "UniqueDocB")
        ledger.reconcile(with: [earlierUntitled, laterMatching], registry: store)

        let earlierHandle = try #require(ledger.handle(for: earlierUntitled.token))
        let laterHandle = try #require(ledger.handle(for: laterMatching.token))
        #expect(ledger.target(for: earlierHandle, registry: store) == .unresolvedDockMinimizedItem(earlierHandle))
        expectWindowTarget(
            try #require(ledger.target(for: laterHandle, registry: store)),
            identity: windowB,
            handle: laterHandle
        )
    }

    @Test
    func unminimizedWindowUnbindsFromDockLedger() throws {
        let ledger = MinimizedDockLedger()
        let windowIdentity = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(
                    name: "Repro",
                    title: "Repro",
                    processIdentifier: 100,
                    windowIdentity: windowIdentity,
                    lastMinimizedAt: minimizedAt(10)
                ),
            ]
        )
        let item = dockItem(processIdentifier: 700, title: "Repro")
        ledger.reconcile(with: [item], registry: store)
        let handle = try #require(ledger.handle(for: item.token))
        expectWindowTarget(
            try #require(ledger.target(for: handle, registry: store)),
            identity: windowIdentity,
            handle: handle
        )

        let visibleSnapshot = WindowRecordSnapshot(
            identity: windowIdentity,
            appIdentity: appIdentity(name: "Repro", processIdentifier: 100),
            ownerProcessIdentifier: 100,
            title: "Repro",
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            isMinimized: false,
            isFocused: true,
            isMain: true,
            isFullScreen: false,
            lastMinimizedAt: nil,
            boundDockMinimizedHandle: nil
        )
        store.snapshotsByIdentity[windowIdentity] = visibleSnapshot

        #expect(ledger.target(for: handle, registry: store) == .unresolvedDockMinimizedItem(handle))
        ledger.reconcile(with: [item], registry: store)
        #expect(ledger.target(for: handle, registry: store) == .unresolvedDockMinimizedItem(handle))
    }

    @Test
    func duplicateExactTitleMatchesDoNotFallThroughToUntitledAppNameMatch() throws {
        let ledger = MinimizedDockLedger()
        let exact1 = WindowIdentity()
        let exact2 = WindowIdentity()
        let untitledAppMatch = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(name: "Other", title: "Settings", processIdentifier: 100, windowIdentity: exact1, lastMinimizedAt: nil),
                snapshot(name: "Other2", title: "Settings", processIdentifier: 101, windowIdentity: exact2, lastMinimizedAt: nil),
                snapshot(name: "Settings", title: "", processIdentifier: 102, windowIdentity: untitledAppMatch, lastMinimizedAt: nil),
            ]
        )
        let item = dockItem(processIdentifier: 700, title: "Settings")
        ledger.reconcile(with: [item], registry: store)

        let handle = try #require(ledger.handle(for: item.token))
        #expect(ledger.target(for: handle, registry: store) == .unresolvedDockMinimizedItem(handle))
    }

    @Test
    func duplicateUnresolvedDockItemTitlesRemainUnboundInPassOne() throws {
        let ledger = MinimizedDockLedger()
        let doc = WindowIdentity()
        let store = FakeDockBindingStore(
            eligibleSnapshots: [
                snapshot(name: "Editor", title: "Untitled", processIdentifier: 100, windowIdentity: doc, lastMinimizedAt: nil),
            ]
        )
        let item1 = dockItem(processIdentifier: 700, title: "Untitled")
        let item2 = dockItem(processIdentifier: 701, title: "Untitled")
        ledger.reconcile(with: [item1, item2], registry: store)

        let handle1 = try #require(ledger.handle(for: item1.token))
        let handle2 = try #require(ledger.handle(for: item2.token))
        #expect(ledger.target(for: handle1, registry: store) == .unresolvedDockMinimizedItem(handle1))
        #expect(ledger.target(for: handle2, registry: store) == .unresolvedDockMinimizedItem(handle2))
    }

    private func expectWindowTarget(
        _ target: InteractionTarget,
        identity: WindowIdentity,
        handle: DockMinimizedItemHandle
    ) {
        guard case .window(let resolvedWindowIdentity, _, let source) = target else {
            Issue.record("expected minimized Dock item to resolve to a window target")
            return
        }

        #expect(resolvedWindowIdentity == identity)
        #expect(source == .dockMinimizedItem(handle))
    }

    private func minimizedAt(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }
}
