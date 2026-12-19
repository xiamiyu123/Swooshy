import Foundation

@MainActor
func yieldForPendingMainActorWork() async {
    for _ in 0 ..< 3 {
        await Task.yield()
    }
}

final class ScopedUserDefaults {
    let suiteName: String
    let defaults: UserDefaults

    init(prefix: String) {
        let suiteName = "\(prefix).\(UUID().uuidString)"
        self.suiteName = suiteName
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        self.defaults = defaults
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

final class ScopedUserDefaultsPool {
    private var entries: [ScopedUserDefaults] = []

    func make(prefix: String) -> UserDefaults {
        let scoped = ScopedUserDefaults(prefix: prefix)
        entries.append(scoped)
        return scoped.defaults
    }
}
