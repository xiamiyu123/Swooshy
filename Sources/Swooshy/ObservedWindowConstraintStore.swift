import CoreGraphics
import Foundation

@MainActor
final class ObservedWindowConstraintStore {
    private static let persistenceKey = "windowManager.observedWindowConstraintStore"
    private static let expirationInterval: TimeInterval = 7 * 24 * 60 * 60
    private static let readRefreshDirtyInterval: TimeInterval = 60 * 60
    private static let maxStoredApplications = 128
    private static let defaultAutosaveInterval: TimeInterval = 60 * 60

    private struct PersistedSnapshot: Codable {
        var applications: [PersistedApplicationConstraints]
    }

    private struct PersistedApplicationConstraints: Codable {
        var applicationKey: String
        var sharedSizeBounds: WindowActionPreview.SizeBounds
        var observations: [PersistedActionObservation]
        var lastUsedAt: Date
        var verifiedMaximumWidth: CGFloat?
        var verifiedMaximumHeight: CGFloat?
    }

    private struct PersistedActionObservation: Codable {
        var action: WindowAction
        var observation: WindowActionPreview.Observation
    }

    private struct ApplicationConstraints {
        var sharedSizeBounds = WindowActionPreview.SizeBounds(
            minimumWidth: nil,
            maximumWidth: nil,
            minimumHeight: nil,
            maximumHeight: nil
        )
        var observationsByAction: [WindowAction: WindowActionPreview.Observation] = [:]
        var lastUsedAt: Date
        var verifiedMaximumWidth: CGFloat? = nil
        var verifiedMaximumHeight: CGFloat? = nil
    }

    private enum PersistedStoreValidationError: LocalizedError {
        case duplicateApplicationKey(String)
        case duplicateObservationAction(WindowAction, applicationKey: String)

        var errorDescription: String? {
            switch self {
            case .duplicateApplicationKey(let key):
                return "duplicate application key \(key)"
            case .duplicateObservationAction(let action, let applicationKey):
                return "duplicate observation action \(action.rawValue) for \(applicationKey)"
            }
        }
    }

    private let userDefaults: UserDefaults
    private let now: () -> Date
    private let autosaveInterval: TimeInterval
    private var autosaveTimer: Timer?
    private var constraintsByApplicationKey: [String: ApplicationConstraints] = [:]
    private var hasPendingPersistence = false

    init(
        userDefaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        autosaveInterval: TimeInterval = ObservedWindowConstraintStore.defaultAutosaveInterval
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.autosaveInterval = autosaveInterval

        loadPersistedConstraints()
        scheduleAutosaveIfNeeded()
    }

    deinit {
        guard Thread.isMainThread else {
            return
        }

        MainActor.assumeIsolated {
            autosaveTimer?.invalidate()
            autosaveTimer = nil
        }
    }

    func observation(
        for applicationKey: String,
        action: WindowAction
    ) -> WindowActionPreview.Observation? {
        pruneExpiredConstraints()

        guard var applicationConstraints = constraintsByApplicationKey[applicationKey] else {
            return nil
        }

        let currentDate = now()
        if currentDate.timeIntervalSince(applicationConstraints.lastUsedAt) >= Self.readRefreshDirtyInterval {
            applicationConstraints.lastUsedAt = currentDate
            constraintsByApplicationKey[applicationKey] = applicationConstraints
            hasPendingPersistence = true
        }

        if let actionObservation = applicationConstraints.observationsByAction[action] {
            guard
                actionObservation.sizeBounds.hasConstraints ||
                actionObservation.horizontalAnchor != nil ||
                actionObservation.verticalAnchor != nil
            else {
                return nil
            }

            return actionObservation
        }

        guard applicationConstraints.sharedSizeBounds.hasConstraints else {
            return nil
        }

        return WindowActionPreview.Observation(
            sizeBounds: applicationConstraints.sharedSizeBounds,
            horizontalAnchor: nil,
            verticalAnchor: nil
        )
    }

    func sharedSizeBounds(for applicationKey: String) -> WindowActionPreview.SizeBounds? {
        pruneExpiredConstraints()

        guard var applicationConstraints = constraintsByApplicationKey[applicationKey] else {
            return nil
        }

        let currentDate = now()
        if currentDate.timeIntervalSince(applicationConstraints.lastUsedAt) >= Self.readRefreshDirtyInterval {
            applicationConstraints.lastUsedAt = currentDate
            constraintsByApplicationKey[applicationKey] = applicationConstraints
            hasPendingPersistence = true
        }

        guard applicationConstraints.sharedSizeBounds.hasConstraints else {
            return nil
        }

        return applicationConstraints.sharedSizeBounds
    }

    func dockingSizeBounds(for applicationKey: String) -> WindowActionPreview.SizeBounds? {
        guard var bounds = sharedSizeBounds(for: applicationKey),
              let entry = constraintsByApplicationKey[applicationKey]
        else { return nil }
        // Legacy maxima were learned from immediate readback. Keep the cache,
        // but only confirmed maxima may prevent a larger docking request.
        bounds.maximumWidth = entry.verifiedMaximumWidth
        bounds.maximumHeight = entry.verifiedMaximumHeight
        return bounds.hasConstraints ? bounds : nil
    }

    func record(
        sizeBounds: WindowActionPreview.SizeBounds,
        horizontalAnchor: WindowActionPreview.AxisAnchor?,
        verticalAnchor: WindowActionPreview.AxisAnchor?,
        action: WindowAction,
        for applicationKey: String
    ) {
        pruneExpiredConstraints()

        let currentDate = now()
        var applicationConstraints = constraintsByApplicationKey[applicationKey] ?? ApplicationConstraints(
            lastUsedAt: currentDate
        )

        if sizeBounds.hasConstraints {
            applicationConstraints.sharedSizeBounds = mergedConstraintSizeBounds(
                applicationConstraints.sharedSizeBounds,
                with: sizeBounds
            )
        }

        if let incomingMaximumWidth = sizeBounds.maximumWidth {
            if let existingVerified = applicationConstraints.verifiedMaximumWidth {
                applicationConstraints.verifiedMaximumWidth = min(existingVerified, incomingMaximumWidth)
            } else {
                applicationConstraints.verifiedMaximumWidth = incomingMaximumWidth
            }
        }
        if let minimumWidth = applicationConstraints.sharedSizeBounds.minimumWidth,
           let verifiedMaximumWidth = applicationConstraints.verifiedMaximumWidth,
           verifiedMaximumWidth < minimumWidth {
            applicationConstraints.verifiedMaximumWidth = nil
        } else if applicationConstraints.sharedSizeBounds.maximumWidth == nil {
            applicationConstraints.verifiedMaximumWidth = nil
        }

        if let incomingMaximumHeight = sizeBounds.maximumHeight {
            if let existingVerified = applicationConstraints.verifiedMaximumHeight {
                applicationConstraints.verifiedMaximumHeight = min(existingVerified, incomingMaximumHeight)
            } else {
                applicationConstraints.verifiedMaximumHeight = incomingMaximumHeight
            }
        }
        if let minimumHeight = applicationConstraints.sharedSizeBounds.minimumHeight,
           let verifiedMaximumHeight = applicationConstraints.verifiedMaximumHeight,
           verifiedMaximumHeight < minimumHeight {
            applicationConstraints.verifiedMaximumHeight = nil
        } else if applicationConstraints.sharedSizeBounds.maximumHeight == nil {
            applicationConstraints.verifiedMaximumHeight = nil
        }

        if var existingObservation = applicationConstraints.observationsByAction[action] {
            existingObservation.sizeBounds = mergedConstraintSizeBounds(
                existingObservation.sizeBounds,
                with: sizeBounds
            )
            if let horizontalAnchor {
                existingObservation.horizontalAnchor = horizontalAnchor
            }
            if let verticalAnchor {
                existingObservation.verticalAnchor = verticalAnchor
            }
            applicationConstraints.observationsByAction[action] = existingObservation
        } else {
            applicationConstraints.observationsByAction[action] = WindowActionPreview.Observation(
                sizeBounds: sizeBounds,
                horizontalAnchor: horizontalAnchor,
                verticalAnchor: verticalAnchor
            )
        }

        applicationConstraints.lastUsedAt = currentDate
        constraintsByApplicationKey[applicationKey] = applicationConstraints
        evictOverflowApplicationsIfNeeded()
        hasPendingPersistence = true
    }

    func discardBoundsContradicted(by size: CGSize, for applicationKey: String) {
        guard var constraints = constraintsByApplicationKey[applicationKey] else { return }
        var didChange = false

        let nextSharedSizeBounds = constraints.sharedSizeBounds.removingBoundsContradicted(by: size)
        if nextSharedSizeBounds != constraints.sharedSizeBounds {
            constraints.sharedSizeBounds = nextSharedSizeBounds
            didChange = true
        }
        if let verifiedMaximumWidth = constraints.verifiedMaximumWidth, size.width > verifiedMaximumWidth + 1 {
            constraints.verifiedMaximumWidth = nil
            didChange = true
        }
        if let verifiedMaximumHeight = constraints.verifiedMaximumHeight, size.height > verifiedMaximumHeight + 1 {
            constraints.verifiedMaximumHeight = nil
            didChange = true
        }
        let nextObservations = constraints.observationsByAction.compactMapValues { observation -> WindowActionPreview.Observation? in
            var updated = observation
            updated.sizeBounds = observation.sizeBounds.removingBoundsContradicted(by: size)
            guard
                updated.sizeBounds.hasConstraints ||
                updated.horizontalAnchor != nil ||
                updated.verticalAnchor != nil
            else {
                return nil
            }
            return updated
        }
        if nextObservations != constraints.observationsByAction {
            constraints.observationsByAction = nextObservations
            didChange = true
        }

        guard didChange else { return }
        if !constraints.sharedSizeBounds.hasConstraints && constraints.observationsByAction.isEmpty {
            constraintsByApplicationKey.removeValue(forKey: applicationKey)
        } else {
            constraintsByApplicationKey[applicationKey] = constraints
        }
        hasPendingPersistence = true
    }

    func flushPersistedConstraints() {
        persistIfNeeded(force: true)
    }

    func shutdown() {
        autosaveTimer?.invalidate()
        autosaveTimer = nil
        flushPersistedConstraints()
    }

    static func resetPersistedConstraints(in userDefaults: UserDefaults = .standard) {
        userDefaults.removeObject(forKey: persistenceKey)
    }

    private func loadPersistedConstraints() {
        guard let data = userDefaults.data(forKey: Self.persistenceKey) else {
            return
        }

        do {
            let snapshot = try JSONDecoder().decode(PersistedSnapshot.self, from: data)
            constraintsByApplicationKey = try Self.applicationConstraintsByKey(from: snapshot)
            pruneExpiredConstraints()
            if evictOverflowApplicationsIfNeeded() {
                hasPendingPersistence = true
            }
            if hasPendingPersistence {
                persistIfNeeded(force: true)
            }
        } catch {
            DebugLog.error(
                DebugLog.windows,
                "Failed to decode observed window constraint store, clearing persisted cache: \(error.localizedDescription)"
            )
            constraintsByApplicationKey = [:]
            hasPendingPersistence = false
            userDefaults.removeObject(forKey: Self.persistenceKey)
        }
    }

    private static func applicationConstraintsByKey(
        from snapshot: PersistedSnapshot
    ) throws -> [String: ApplicationConstraints] {
        var constraintsByApplicationKey: [String: ApplicationConstraints] = [:]

        for application in snapshot.applications {
            guard constraintsByApplicationKey[application.applicationKey] == nil else {
                throw PersistedStoreValidationError.duplicateApplicationKey(application.applicationKey)
            }

            constraintsByApplicationKey[application.applicationKey] = ApplicationConstraints(
                sharedSizeBounds: application.sharedSizeBounds,
                observationsByAction: try observationsByAction(
                    from: application.observations,
                    applicationKey: application.applicationKey
                ),
                lastUsedAt: application.lastUsedAt,
                verifiedMaximumWidth: application.verifiedMaximumWidth,
                verifiedMaximumHeight: application.verifiedMaximumHeight
            )
        }

        return constraintsByApplicationKey
    }

    private static func observationsByAction(
        from persistedObservations: [PersistedActionObservation],
        applicationKey: String
    ) throws -> [WindowAction: WindowActionPreview.Observation] {
        var observationsByAction: [WindowAction: WindowActionPreview.Observation] = [:]

        for persistedObservation in persistedObservations {
            guard observationsByAction[persistedObservation.action] == nil else {
                throw PersistedStoreValidationError.duplicateObservationAction(
                    persistedObservation.action,
                    applicationKey: applicationKey
                )
            }

            observationsByAction[persistedObservation.action] = persistedObservation.observation
        }

        return observationsByAction
    }

    private func scheduleAutosaveIfNeeded() {
        guard autosaveInterval > 0 else {
            return
        }

        let timer = Timer.scheduledTimer(withTimeInterval: autosaveInterval, repeats: true) { [weak self] _ in
            guard let self else {
                return
            }

            Task { @MainActor in
                self.persistIfNeeded()
            }
        }
        timer.tolerance = min(60, autosaveInterval * 0.1)
        autosaveTimer = timer
    }

    private func pruneExpiredConstraints(referenceDate: Date? = nil) {
        let currentDate = referenceDate ?? now()
        let cutoffDate = currentDate.addingTimeInterval(-Self.expirationInterval)
        let originalCount = constraintsByApplicationKey.count

        constraintsByApplicationKey = constraintsByApplicationKey.filter { _, constraints in
            constraints.lastUsedAt >= cutoffDate
        }

        if constraintsByApplicationKey.count != originalCount {
            hasPendingPersistence = true
        }
    }

    @discardableResult
    private func evictOverflowApplicationsIfNeeded() -> Bool {
        guard constraintsByApplicationKey.count > Self.maxStoredApplications else {
            return false
        }
        let keysToRemove = constraintsByApplicationKey
            .sorted { $0.value.lastUsedAt < $1.value.lastUsedAt }
            .prefix(constraintsByApplicationKey.count - Self.maxStoredApplications)
            .map(\.key)
        for key in keysToRemove {
            constraintsByApplicationKey.removeValue(forKey: key)
        }
        return !keysToRemove.isEmpty
    }

    private func persistIfNeeded(force: Bool = false) {
        pruneExpiredConstraints()

        guard force || hasPendingPersistence else {
            return
        }

        guard !constraintsByApplicationKey.isEmpty else {
            userDefaults.removeObject(forKey: Self.persistenceKey)
            hasPendingPersistence = false
            return
        }

        let applications = constraintsByApplicationKey
            .sorted { $0.key < $1.key }
            .map { applicationKey, constraints in
                let observations = constraints.observationsByAction
                    .sorted { $0.key.rawValue < $1.key.rawValue }
                    .map { action, observation in
                        PersistedActionObservation(action: action, observation: observation)
                    }

                return PersistedApplicationConstraints(
                    applicationKey: applicationKey,
                    sharedSizeBounds: constraints.sharedSizeBounds,
                    observations: observations,
                    lastUsedAt: constraints.lastUsedAt,
                    verifiedMaximumWidth: constraints.verifiedMaximumWidth,
                    verifiedMaximumHeight: constraints.verifiedMaximumHeight
                )
            }

        do {
            let data = try JSONEncoder().encode(PersistedSnapshot(applications: applications))
            userDefaults.set(data, forKey: Self.persistenceKey)
            hasPendingPersistence = false
        } catch {
            DebugLog.error(
                DebugLog.windows,
                "Failed to persist observed window constraint store: \(error.localizedDescription)"
            )
        }
    }
}

private extension WindowActionPreview.SizeBounds {
    func removingBoundsContradicted(by size: CGSize) -> Self {
        Self(
            minimumWidth: minimumWidth.flatMap { size.width < $0 - 1 ? nil : $0 },
            maximumWidth: maximumWidth.flatMap { size.width > $0 + 1 ? nil : $0 },
            minimumHeight: minimumHeight.flatMap { size.height < $0 - 1 ? nil : $0 },
            maximumHeight: maximumHeight.flatMap { size.height > $0 + 1 ? nil : $0 }
        )
    }
}

private func mergedConstraintSizeBounds(
    _ lhs: WindowActionPreview.SizeBounds,
    with rhs: WindowActionPreview.SizeBounds
) -> WindowActionPreview.SizeBounds {
    let mergedBounds = WindowActionPreview.SizeBounds(
        minimumWidth: mergeConstraintMaximum(lhs.minimumWidth, rhs.minimumWidth),
        maximumWidth: mergeConstraintMinimum(lhs.maximumWidth, rhs.maximumWidth),
        minimumHeight: mergeConstraintMaximum(lhs.minimumHeight, rhs.minimumHeight),
        maximumHeight: mergeConstraintMinimum(lhs.maximumHeight, rhs.maximumHeight)
    )

    return normalizedConstraintSizeBounds(mergedBounds, favoring: rhs)
}

private func mergeConstraintMaximum(_ lhs: CGFloat?, _ rhs: CGFloat?) -> CGFloat? {
    mergeConstraintValues(lhs, rhs, combine: max)
}

private func mergeConstraintMinimum(_ lhs: CGFloat?, _ rhs: CGFloat?) -> CGFloat? {
    mergeConstraintValues(lhs, rhs, combine: min)
}

private func mergeConstraintValues(
    _ lhs: CGFloat?,
    _ rhs: CGFloat?,
    combine: (CGFloat, CGFloat) -> CGFloat
) -> CGFloat? {
    if let lhs, let rhs {
        return combine(lhs, rhs)
    }

    return lhs ?? rhs
}

private func normalizedConstraintSizeBounds(
    _ bounds: WindowActionPreview.SizeBounds,
    favoring latest: WindowActionPreview.SizeBounds
) -> WindowActionPreview.SizeBounds {
    WindowActionPreview.SizeBounds(
        minimumWidth: normalizedConstraintMinimum(
            minimum: bounds.minimumWidth,
            maximum: bounds.maximumWidth,
            latestMinimum: latest.minimumWidth,
            latestMaximum: latest.maximumWidth
        ),
        maximumWidth: normalizedConstraintMaximum(
            minimum: bounds.minimumWidth,
            maximum: bounds.maximumWidth,
            latestMinimum: latest.minimumWidth,
            latestMaximum: latest.maximumWidth
        ),
        minimumHeight: normalizedConstraintMinimum(
            minimum: bounds.minimumHeight,
            maximum: bounds.maximumHeight,
            latestMinimum: latest.minimumHeight,
            latestMaximum: latest.maximumHeight
        ),
        maximumHeight: normalizedConstraintMaximum(
            minimum: bounds.minimumHeight,
            maximum: bounds.maximumHeight,
            latestMinimum: latest.minimumHeight,
            latestMaximum: latest.maximumHeight
        )
    )
}

private func normalizedConstraintMinimum(
    minimum: CGFloat?,
    maximum: CGFloat?,
    latestMinimum: CGFloat?,
    latestMaximum: CGFloat?
) -> CGFloat? {
    guard
        let minimum,
        let maximum,
        minimum > maximum
    else {
        return minimum
    }

    if latestMaximum != nil, latestMinimum == nil {
        return nil
    }
    if latestMinimum != nil, latestMaximum != nil {
        return latestMinimum ?? minimum
    }

    return minimum
}

private func normalizedConstraintMaximum(
    minimum: CGFloat?,
    maximum: CGFloat?,
    latestMinimum: CGFloat?,
    latestMaximum: CGFloat?
) -> CGFloat? {
    guard
        let minimum,
        let maximum,
        minimum > maximum
    else {
        return maximum
    }

    if latestMinimum != nil, latestMaximum == nil {
        return nil
    }
    if latestMinimum != nil, latestMaximum != nil {
        guard let latestMin = latestMinimum, let latestMax = latestMaximum else {
            return maximum
        }
        return max(latestMin, latestMax)
    }

    return maximum
}
