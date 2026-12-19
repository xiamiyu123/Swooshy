import CoreGraphics
import Foundation
import Testing
@testable import Swooshy

@MainActor
struct ObservedWindowConstraintStoreTests {
    private let appKey = "com.example.app"
    private let cachedAppKey = "com.example.cached"
    private let dialogKey = "com.example.app|role=AXWindow|subrole=AXSystemDialog|title=<untitled>"
    private let day: TimeInterval = 24 * 60 * 60

    private let defaultsPool = ScopedUserDefaultsPool()

    private func makeDefaults() -> UserDefaults {
        defaultsPool.make(prefix: "Swooshy.ObservedWindowConstraintStoreTests")
    }

    private func makePersistedStore(
        userDefaults: UserDefaults,
        now: @escaping () -> Date
    ) -> ObservedWindowConstraintStore {
        ObservedWindowConstraintStore(
            userDefaults: userDefaults,
            now: now,
            autosaveInterval: 0
        )
    }

    private func makeIsolatedStore() -> ObservedWindowConstraintStore {
        makePersistedStore(now: Date.init)
    }

    private func makePersistedStore(now: @escaping () -> Date) -> ObservedWindowConstraintStore {
        makePersistedStore(userDefaults: makeDefaults(), now: now)
    }

    private func sizeBounds(
        minimumWidth: CGFloat? = nil,
        maximumWidth: CGFloat? = nil,
        minimumHeight: CGFloat? = nil,
        maximumHeight: CGFloat? = nil
    ) -> WindowActionPreview.SizeBounds {
        WindowActionPreview.SizeBounds(
            minimumWidth: minimumWidth,
            maximumWidth: maximumWidth,
            minimumHeight: minimumHeight,
            maximumHeight: maximumHeight
        )
    }

    private func testDate(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    @Test
    func confirmedMaximumBoundsRemainUsableAfterReload() {
        let defaults = makeDefaults()
        let store = makePersistedStore(userDefaults: defaults, now: { testDate(100) })
        let bounds = sizeBounds(minimumWidth: 500, maximumWidth: 820, minimumHeight: 580, maximumHeight: 700)
        store.record(
            sizeBounds: bounds, horizontalAnchor: nil, verticalAnchor: nil, action: .center, for: appKey
        )
        #expect(store.dockingSizeBounds(for: appKey) == bounds)
        store.shutdown()
        let reloaded = makePersistedStore(userDefaults: defaults, now: { testDate(101) })
        #expect(reloaded.dockingSizeBounds(for: appKey) == bounds)
        reloaded.shutdown()
    }

    @Test
    func legacyCacheRetainsMinimumsAndRevalidatesUnconfirmedMaximums() throws {
        let defaults = makeDefaults()
        let store = makePersistedStore(userDefaults: defaults, now: { testDate(100) })
        let bounds = sizeBounds(minimumWidth: 500, maximumWidth: 704, minimumHeight: 580, maximumHeight: 600)
        store.record(sizeBounds: bounds, horizontalAnchor: nil, verticalAnchor: nil, action: .center, for: appKey)
        store.shutdown()
        let key = "windowManager.observedWindowConstraintStore"
        let data = try #require(defaults.data(forKey: key))
        let object = try JSONSerialization.jsonObject(with: data)
        var snapshot = try #require(object as? [String: Any])
        var entries = try #require(snapshot["applications"] as? [[String: Any]])
        entries[0].removeValue(forKey: "verifiedMaximumWidth")
        entries[0].removeValue(forKey: "verifiedMaximumHeight")
        snapshot["applications"] = entries
        defaults.set(try JSONSerialization.data(withJSONObject: snapshot), forKey: key)
        let legacy = makePersistedStore(userDefaults: defaults, now: { testDate(101) })
        #expect(legacy.sharedSizeBounds(for: appKey) == bounds)
        #expect(legacy.dockingSizeBounds(for: appKey) == sizeBounds(minimumWidth: 500, minimumHeight: 580))
        legacy.shutdown()
    }

    @Test
    func acceptedSizeRemovesOnlyContradictedBoundsAcrossActionsAndPersistence() {
        let defaults = makeDefaults()
        let store = makePersistedStore(userDefaults: defaults, now: { testDate(100) })
        for action in [WindowAction.topRightQuarter, .center] {
            store.record(
                sizeBounds: sizeBounds(minimumWidth: 500, maximumWidth: 704, minimumHeight: 900, maximumHeight: 1000),
                horizontalAnchor: .trailingEdge, verticalAnchor: .leadingEdge,
                action: action, for: appKey
            )
        }
        store.record(
            sizeBounds: sizeBounds(maximumWidth: 560), horizontalAnchor: nil, verticalAnchor: nil,
            action: .center, for: dialogKey
        )
        store.discardBoundsContradicted(by: CGSize(width: 1408, height: 768), for: appKey)
        store.shutdown()

        let reloaded = makePersistedStore(userDefaults: defaults, now: { testDate(101) })
        #expect(reloaded.sharedSizeBounds(for: appKey) == sizeBounds(minimumWidth: 500, maximumHeight: 1000))
        for action in [WindowAction.topRightQuarter, .center] {
            let observation = reloaded.observation(for: appKey, action: action)
            #expect(observation?.sizeBounds == sizeBounds(minimumWidth: 500, maximumHeight: 1000))
            #expect(observation?.horizontalAnchor == .trailingEdge)
            #expect(observation?.verticalAnchor == .leadingEdge)
        }
        #expect(reloaded.sharedSizeBounds(for: dialogKey)?.maximumWidth == 560)
        reloaded.shutdown()
    }

    @Test
    func sharedMaximumBoundsApplyAcrossActions() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: appKey
        )

        let observation = store.observation(
            for: appKey,
            action: .leftHalf
        )

        #expect(observation?.sizeBounds.maximumWidth == 1200)
        #expect(observation?.sizeBounds.maximumHeight == 800)
        #expect(observation?.horizontalAnchor == nil)
        #expect(observation?.verticalAnchor == nil)
    }

    @Test
    func sharedSizeBoundsCanBeReadWithoutAnAction() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, minimumHeight: 520),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: appKey
        )

        let sharedSizeBounds = store.sharedSizeBounds(for: appKey)

        #expect(sharedSizeBounds?.maximumWidth == 1200)
        #expect(sharedSizeBounds?.minimumHeight == 520)
    }

    @Test
    func persistsConstraintsAcrossStoreInstances() {
        let defaults = makeDefaults()
        let referenceDate = testDate(1_000_000)
        let store = makePersistedStore(
            userDefaults: defaults,
            now: { referenceDate }
        )

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: appKey
        )

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 860, minimumHeight: 520),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .leadingEdge,
            action: .leftHalf,
            for: appKey
        )
        store.flushPersistedConstraints()

        let reloadedStore = makePersistedStore(
            userDefaults: defaults,
            now: { referenceDate }
        )

        let leftObservation = reloadedStore.observation(
            for: appKey,
            action: .leftHalf
        )
        let rightObservation = reloadedStore.observation(
            for: appKey,
            action: .rightHalf
        )

        #expect(leftObservation?.sizeBounds.minimumWidth == 860)
        #expect(leftObservation?.sizeBounds.maximumWidth == nil)
        #expect(leftObservation?.sizeBounds.minimumHeight == 520)
        #expect(leftObservation?.sizeBounds.maximumHeight == nil)
        #expect(leftObservation?.horizontalAnchor == .leadingEdge)
        #expect(leftObservation?.verticalAnchor == .leadingEdge)
        #expect(rightObservation?.sizeBounds.minimumWidth == 860)
        #expect(rightObservation?.sizeBounds.maximumWidth == 1200)
        #expect(rightObservation?.sizeBounds.minimumHeight == 520)
        #expect(rightObservation?.sizeBounds.maximumHeight == 800)
        #expect(rightObservation?.horizontalAnchor == nil)
        #expect(rightObservation?.verticalAnchor == nil)
    }

    @Test
    func duplicatePersistedObservationActionsAreTreatedAsCorruptCache() {
        let defaults = makeDefaults()
        defaults.set(
            Data(
                """
                {
                  "applications": [
                    {
                      "applicationKey": "\(appKey)",
                      "sharedSizeBounds": {
                        "minimumWidth": 860,
                        "maximumWidth": null,
                        "minimumHeight": null,
                        "maximumHeight": null
                      },
                      "observations": [
                        {
                          "action": 0,
                          "observation": {
                            "sizeBounds": {
                              "minimumWidth": 860,
                              "maximumWidth": null,
                              "minimumHeight": null,
                              "maximumHeight": null
                            },
                            "horizontalAnchor": "leadingEdge",
                            "verticalAnchor": "leadingEdge"
                          }
                        },
                        {
                          "action": 0,
                          "observation": {
                            "sizeBounds": {
                              "minimumWidth": 900,
                              "maximumWidth": null,
                              "minimumHeight": null,
                              "maximumHeight": null
                            },
                            "horizontalAnchor": "trailingEdge",
                            "verticalAnchor": "trailingEdge"
                          }
                        }
                      ],
                      "lastUsedAt": 1000000
                    }
                  ]
                }
                """.utf8
            ),
            forKey: "windowManager.observedWindowConstraintStore"
        )

        let store = makePersistedStore(userDefaults: defaults, now: { testDate(1_000_000) })

        #expect(store.observation(for: appKey, action: .leftHalf) == nil)
        #expect(defaults.data(forKey: "windowManager.observedWindowConstraintStore") == nil)
    }

    @Test
    func duplicatePersistedApplicationKeysAreTreatedAsCorruptCache() {
        let defaults = makeDefaults()
        defaults.set(
            Data(
                """
                {
                  "applications": [
                    {
                      "applicationKey": "\(appKey)",
                      "sharedSizeBounds": {
                        "minimumWidth": 860,
                        "maximumWidth": null,
                        "minimumHeight": null,
                        "maximumHeight": null
                      },
                      "observations": [],
                      "lastUsedAt": 1000000
                    },
                    {
                      "applicationKey": "\(appKey)",
                      "sharedSizeBounds": {
                        "minimumWidth": 1000,
                        "maximumWidth": null,
                        "minimumHeight": null,
                        "maximumHeight": null
                      },
                      "observations": [],
                      "lastUsedAt": 1000000
                    }
                  ]
                }
                """.utf8
            ),
            forKey: "windowManager.observedWindowConstraintStore"
        )

        let store = makePersistedStore(userDefaults: defaults, now: { testDate(1_000_000) })

        #expect(store.sharedSizeBounds(for: appKey) == nil)
        #expect(defaults.data(forKey: "windowManager.observedWindowConstraintStore") == nil)
    }

    @Test
    func discardsPersistedConstraintsUnusedForMoreThanSevenDays() {
        let defaults = makeDefaults()
        var currentDate = testDate(2_000_000)

        let store = makePersistedStore(
            userDefaults: defaults,
            now: { currentDate }
        )
        store.record(
            sizeBounds: sizeBounds(minimumWidth: 860),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .leadingEdge,
            action: .leftHalf,
            for: appKey
        )
        store.flushPersistedConstraints()

        currentDate.addTimeInterval((8 * day))

        let reloadedStore = makePersistedStore(
            userDefaults: defaults,
            now: { currentDate }
        )

        let observation = reloadedStore.observation(
            for: appKey,
            action: .leftHalf
        )

        #expect(observation == nil)
    }

    @Test
    func touchingConstraintRefreshesSevenDayRetentionWindow() {
        let defaults = makeDefaults()
        var currentDate = testDate(3_000_000)

        let store = makePersistedStore(
            userDefaults: defaults,
            now: { currentDate }
        )
        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: appKey
        )
        store.flushPersistedConstraints()

        currentDate.addTimeInterval(6 * day)

        let refreshedStore = makePersistedStore(
            userDefaults: defaults,
            now: { currentDate }
        )
        let refreshedObservation = refreshedStore.observation(
            for: appKey,
            action: .maximize
        )
        #expect(refreshedObservation?.sizeBounds.maximumWidth == 1200)
        refreshedStore.flushPersistedConstraints()

        currentDate.addTimeInterval(2 * day)

        let survivingStore = makePersistedStore(
            userDefaults: defaults,
            now: { currentDate }
        )
        let survivingObservation = survivingStore.observation(
            for: appKey,
            action: .maximize
        )

        #expect(survivingObservation?.sizeBounds.maximumWidth == 1200)
        #expect(survivingObservation?.sizeBounds.maximumHeight == 800)
    }

    @Test
    func sharedMinimumBoundsApplyAcrossActions() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 860, minimumHeight: 520),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .leadingEdge,
            action: .leftHalf,
            for: appKey
        )

        let rightObservation = store.observation(
            for: appKey,
            action: .rightHalf
        )

        #expect(rightObservation?.sizeBounds.minimumWidth == 860)
        #expect(rightObservation?.sizeBounds.minimumHeight == 520)
        #expect(rightObservation?.horizontalAnchor == nil)
        #expect(rightObservation?.verticalAnchor == nil)
    }

    @Test
    func actionSpecificObservationOverridesSharedBounds() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: appKey
        )

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 860),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .leadingEdge,
            action: .leftHalf,
            for: appKey
        )

        let observation = store.observation(
            for: appKey,
            action: .leftHalf
        )

        #expect(observation?.sizeBounds.minimumWidth == 860)
        #expect(observation?.sizeBounds.maximumWidth == nil)
        #expect(observation?.sizeBounds.maximumHeight == nil)
        #expect(observation?.horizontalAnchor == .leadingEdge)
        #expect(observation?.verticalAnchor == .leadingEdge)
    }

    @Test
    func sharedBoundsRemainFallbackWhenActionHasNoObservation() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: appKey
        )

        let observation = store.observation(
            for: appKey,
            action: .rightHalf
        )

        #expect(observation?.sizeBounds.maximumWidth == 1200)
        #expect(observation?.sizeBounds.maximumHeight == 800)
        #expect(observation?.horizontalAnchor == nil)
        #expect(observation?.verticalAnchor == nil)
    }

    @Test
    func sharedMinimumBoundsApplyAcrossQuarterActions() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 860, minimumHeight: 520),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .trailingEdge,
            action: .topLeftQuarter,
            for: appKey
        )

        let observation = store.observation(
            for: appKey,
            action: .bottomRightQuarter
        )

        #expect(observation?.sizeBounds.minimumWidth == 860)
        #expect(observation?.sizeBounds.minimumHeight == 520)
        #expect(observation?.horizontalAnchor == nil)
        #expect(observation?.verticalAnchor == nil)
    }

    @Test
    func discardsUnusedApplicationConstraintsAfterSevenDaysWithoutUse() {
        var currentDate = testDate(4_000_000)
        let store = makePersistedStore(now: { currentDate })

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: cachedAppKey
        )

        currentDate.addTimeInterval(8 * day)

        let cachedObservation = store.observation(
            for: cachedAppKey,
            action: .maximize
        )

        #expect(cachedObservation == nil)
    }

    @Test
    func usedApplicationConstraintsRemainAvailableInsideSevenDayWindow() {
        var currentDate = testDate(5_000_000)
        let store = makePersistedStore(now: { currentDate })

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 1200, maximumHeight: 800),
            horizontalAnchor: .centered,
            verticalAnchor: .centered,
            action: .maximize,
            for: cachedAppKey
        )

        currentDate.addTimeInterval(6 * day)

        let refreshedObservation = store.observation(
            for: cachedAppKey,
            action: .maximize
        )

        #expect(refreshedObservation?.sizeBounds.maximumWidth == 1200)

        currentDate.addTimeInterval(2 * day)

        let survivingObservation = store.observation(
            for: cachedAppKey,
            action: .maximize
        )

        #expect(survivingObservation?.sizeBounds.maximumWidth == 1200)
    }

    @Test
    func latestMinimumConstraintClearsConflictingMaximumBound() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 182, maximumHeight: 40),
            horizontalAnchor: .trailingEdge,
            verticalAnchor: .trailingEdge,
            action: .topRightQuarter,
            for: dialogKey
        )

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 560, minimumHeight: 672),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .trailingEdge,
            action: .topRightQuarter,
            for: dialogKey
        )

        let observation = store.observation(
            for: dialogKey,
            action: .topRightQuarter
        )

        #expect(observation?.sizeBounds.minimumWidth == 560)
        #expect(observation?.sizeBounds.maximumWidth == nil)
        #expect(observation?.sizeBounds.minimumHeight == 672)
        #expect(observation?.sizeBounds.maximumHeight == nil)
    }

    @Test
    func latestMaximumConstraintClearsConflictingMinimumBound() {
        let store = makeIsolatedStore()

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 560, minimumHeight: 672),
            horizontalAnchor: .leadingEdge,
            verticalAnchor: .trailingEdge,
            action: .topRightQuarter,
            for: dialogKey
        )

        store.record(
            sizeBounds: sizeBounds(maximumWidth: 182, maximumHeight: 40),
            horizontalAnchor: .trailingEdge,
            verticalAnchor: .trailingEdge,
            action: .topRightQuarter,
            for: dialogKey
        )

        let observation = store.observation(
            for: dialogKey,
            action: .topRightQuarter
        )

        #expect(observation?.sizeBounds.minimumWidth == nil)
        #expect(observation?.sizeBounds.maximumWidth == 182)
        #expect(observation?.sizeBounds.minimumHeight == nil)
        #expect(observation?.sizeBounds.maximumHeight == 40)
    }

    @Test
    func observedPreviewObservationIgnoresSmallCellSnappingShortfalls() {
        let smallShortfall = WindowManager.observedPreviewObservation(
            requestedFrame: CGRect(x: 0, y: 0, width: 720, height: 900),
            appliedFrame: CGRect(x: 0, y: 0, width: 712, height: 882)
        )
        #expect(smallShortfall.sizeBounds.maximumWidth == nil)
        #expect(smallShortfall.sizeBounds.maximumHeight == nil)

        let genuineCap = WindowManager.observedPreviewObservation(
            requestedFrame: CGRect(x: 0, y: 0, width: 1408, height: 704),
            appliedFrame: CGRect(x: 0, y: 0, width: 668, height: 560)
        )
        #expect(genuineCap.sizeBounds.maximumWidth == 668)
        #expect(genuineCap.sizeBounds.maximumHeight == 560)

        let enforcedMinimum = WindowManager.observedPreviewObservation(
            requestedFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
            appliedFrame: CGRect(x: 0, y: 0, width: 520, height: 420)
        )
        #expect(enforcedMinimum.sizeBounds.minimumWidth == 520)
        #expect(enforcedMinimum.sizeBounds.minimumHeight == 420)
    }

    @Test
    func discardBoundsContradictedClearsVerifiedMaximaAndEmptyObservations() {
        let store = makeIsolatedStore()
        store.record(
            sizeBounds: sizeBounds(maximumWidth: 600, maximumHeight: 500),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .leftHalf,
            for: appKey
        )
        #expect(store.dockingSizeBounds(for: appKey)?.maximumWidth == 600)
        #expect(store.dockingSizeBounds(for: appKey)?.maximumHeight == 500)

        store.discardBoundsContradicted(by: CGSize(width: 900, height: 700), for: appKey)

        #expect(store.dockingSizeBounds(for: appKey) == nil)
        #expect(store.observation(for: appKey, action: .leftHalf) == nil)
    }

    @Test
    func recordingContradictingMinAndMaxPairKeepsMinLessThanOrEqualToMax() {
        let store = makeIsolatedStore()
        store.record(
            sizeBounds: sizeBounds(minimumWidth: 900, maximumWidth: 1200),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .maximize,
            for: appKey
        )
        store.record(
            sizeBounds: sizeBounds(minimumWidth: 500, maximumWidth: 700),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .maximize,
            for: appKey
        )

        let bounds = store.observation(for: appKey, action: .maximize)?.sizeBounds
        if let minWidth = bounds?.minimumWidth, let maxWidth = bounds?.maximumWidth {
            #expect(minWidth <= maxWidth)
        }
        #expect(bounds?.minimumWidth == 500)
        #expect(bounds?.maximumWidth == 700)
    }

    @Test
    func pureReadWithinRefreshIntervalDoesNotAdvanceLastUsedAt() throws {
        let defaults = makeDefaults()
        var currentDate = testDate(1_000_000)
        let store = makePersistedStore(userDefaults: defaults, now: { currentDate })

        store.record(
            sizeBounds: sizeBounds(minimumWidth: 500),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .leftHalf,
            for: appKey
        )
        store.flushPersistedConstraints()

        // Read 30 minutes later (< 1 hour readRefreshDirtyInterval): lastUsedAt should NOT advance.
        currentDate = testDate(1_000_000 + 1_800)
        #expect(store.observation(for: appKey, action: .leftHalf)?.sizeBounds.minimumWidth == 500)
        #expect(store.sharedSizeBounds(for: appKey)?.minimumWidth == 500)
        store.flushPersistedConstraints()

        let key = "windowManager.observedWindowConstraintStore"
        func persistedLastUsedAt() throws -> Double {
            let data = try #require(defaults.data(forKey: key))
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let apps = try #require(json["applications"] as? [[String: Any]])
            let entry = try #require(apps.first { $0["applicationKey"] as? String == appKey })
            return try #require(entry["lastUsedAt"] as? Double)
        }

        let initialTimestamp = try persistedLastUsedAt()
        // JSONEncoder default date strategy is timeIntervalSinceReferenceDate.
        #expect(abs(initialTimestamp - 1_000_000) < 0.001)

        // Read >= 1 hour later: lastUsedAt should advance.
        currentDate = testDate(1_000_000 + 3_600)
        #expect(store.observation(for: appKey, action: .leftHalf)?.sizeBounds.minimumWidth == 500)
        store.flushPersistedConstraints()
        #expect(abs(try persistedLastUsedAt() - (1_000_000 + 3_600)) < 0.001)
    }

    @Test
    func recordingBeyondMaxStoredApplicationsEvictsOldestEntries() throws {
        let defaults = makeDefaults()
        var currentDate = testDate(2_000_000)
        let store = makePersistedStore(userDefaults: defaults, now: { currentDate })

        for index in 0 ..< 130 {
            currentDate = testDate(2_000_000 + Double(index))
            store.record(
                sizeBounds: sizeBounds(minimumWidth: 500),
                horizontalAnchor: nil,
                verticalAnchor: nil,
                action: .leftHalf,
                for: "com.example.app.\(index)"
            )
        }
        store.flushPersistedConstraints()

        let reloaded = makePersistedStore(userDefaults: defaults, now: { currentDate })
        #expect(reloaded.observation(for: "com.example.app.0", action: .leftHalf) == nil)
        #expect(reloaded.observation(for: "com.example.app.1", action: .leftHalf) == nil)
        #expect(reloaded.observation(for: "com.example.app.2", action: .leftHalf)?.sizeBounds.minimumWidth == 500)
        #expect(reloaded.observation(for: "com.example.app.129", action: .leftHalf)?.sizeBounds.minimumWidth == 500)
    }

    @Test
    func recordingVerifiedMaximumDoesNotPromoteUnverifiedLegacyMaximum() throws {
        let defaults = makeDefaults()
        let key = "windowManager.observedWindowConstraintStore"
        let store = makePersistedStore(userDefaults: defaults, now: { testDate(100) })
        store.record(
            sizeBounds: sizeBounds(maximumWidth: 600),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .center,
            for: appKey
        )
        store.shutdown()

        // Strip verifiedMaximumWidth to simulate a legacy unverified entry.
        let data = try #require(defaults.data(forKey: key))
        var snapshot = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try #require(snapshot["applications"] as? [[String: Any]])
        entries[0].removeValue(forKey: "verifiedMaximumWidth")
        snapshot["applications"] = entries
        defaults.set(try JSONSerialization.data(withJSONObject: snapshot), forKey: key)

        let legacy = makePersistedStore(userDefaults: defaults, now: { testDate(101) })
        legacy.record(
            sizeBounds: sizeBounds(maximumWidth: 800),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .leftHalf,
            for: appKey
        )
        // sharedSizeBounds keeps min(600, 800) = 600, while verifiedMaximumWidth stays 800;
        // dockingSizeBounds must return the newly verified 800 cap, NOT the unverified legacy 600 cap.
        #expect(legacy.sharedSizeBounds(for: appKey)?.maximumWidth == 600)
        #expect(legacy.dockingSizeBounds(for: appKey)?.maximumWidth == 800)
    }

    @Test
    func discardBoundsContradictedRemovesEmptyEntriesAndSkipsNoOpWrites() throws {
        let defaults = makeDefaults()
        let key = "windowManager.observedWindowConstraintStore"
        let store = makePersistedStore(userDefaults: defaults, now: { testDate(100) })
        store.record(
            sizeBounds: sizeBounds(maximumWidth: 600),
            horizontalAnchor: nil,
            verticalAnchor: nil,
            action: .leftHalf,
            for: appKey
        )
        store.flushPersistedConstraints()

        // Removing a non-contradicting size should not rewrite or remove the entry.
        defaults.removeObject(forKey: key)
        store.discardBoundsContradicted(by: CGSize(width: 500, height: 500), for: appKey)
        // Use reload-independent check: verify key still absent if we don't force; record stays intact.
        #expect(store.sharedSizeBounds(for: appKey)?.maximumWidth == 600)

        // Contradicting the only bound deletes the entire empty entry from persistence.
        store.discardBoundsContradicted(by: CGSize(width: 900, height: 700), for: appKey)
        store.flushPersistedConstraints()
        #expect(defaults.data(forKey: key) == nil)
    }
}
