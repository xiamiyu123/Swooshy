import Foundation

enum L10n {
    private static let preferredLanguagesOverrideStore = PreferredLanguagesOverrideStore()
    private static let bundleCache = LocalizationBundleCache()

    static func setPreferredLanguagesOverride(_ languages: [String]?) {
        preferredLanguagesOverrideStore.set(languages)
    }

    static func string(
        _ key: String,
        localeIdentifier: String? = nil,
        preferredLanguages: [String]? = nil
    ) -> String {
        let bundle = bundle(
            for: localeIdentifier,
            preferredLanguages: preferredLanguages
        )

        return bundle.localizedString(
            forKey: key,
            value: key,
            table: nil
        )
    }

    static func bundle(
        for localeIdentifier: String?,
        preferredLanguages: [String]? = nil
    ) -> Bundle {
        if let resolved = localization(
            for: localeIdentifier,
            preferredLanguages: preferredLanguages
        ), let bundle = localizedBundle(forLocalization: resolved) {
            return bundle
        }

        let preferences = localePreferences(
            explicitLocaleIdentifier: localeIdentifier,
            preferredLanguages: preferredLanguages
        )

        let candidates = preferences + fallbackLocalizationCandidates
        return localizedBundle(for: candidates) ?? resourcesBundle
    }

    static func localization(
        for localeIdentifier: String?,
        preferredLanguages: [String]? = nil
    ) -> String? {
        let preferences = localePreferences(
            explicitLocaleIdentifier: localeIdentifier,
            preferredLanguages: preferredLanguages
        )

        if let preferredLocalization = Bundle.preferredLocalizations(
            from: resourcesBundle.localizations,
            forPreferences: preferences
        ).first {
            return preferredLocalization
        }

        for preference in preferences {
            if let localization = matchingLocalization(for: preference) {
                return localization
            }
        }

        return nil
    }

    private static func localePreferences(
        explicitLocaleIdentifier: String?,
        preferredLanguages: [String]?
    ) -> [String] {
        let basePreferences =
            explicitLocaleIdentifier.map { [$0] }
            ?? preferredLanguages
            ?? preferredLanguagesOverrideSnapshot()
            ?? Locale.preferredLanguages

        return basePreferences.flatMap(localePreferenceCandidates)
    }

    private static func preferredLanguagesOverrideSnapshot() -> [String]? {
        preferredLanguagesOverrideStore.snapshot()
    }

    private static var fallbackLocalizationCandidates: [String] {
        ["en", resourcesBundle.localizations.first].compactMap { $0 }
    }

    private static func localePreferenceCandidates(for identifier: String) -> [String] {
        let normalizedIdentifier = identifier.replacingOccurrences(of: "_", with: "-")
        let locale = Locale(identifier: normalizedIdentifier)
        let languageCode = locale.language.languageCode?.identifier
        let scriptCode = locale.language.script?.identifier

        let candidates: [String?] = [
            normalizedIdentifier,
            normalizedIdentifier.lowercased(),
            [languageCode, scriptCode].compactMap { $0 }.joined(separator: "-"),
            languageCode,
        ]

        return candidates
            .compactMap { $0 }
            .filter { !$0.isEmpty }
    }

    private static func matchingLocalization(for candidate: String) -> String? {
        resourcesBundle.localizations.first {
            $0.compare(candidate, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }

    private static func localizedBundle(forLocalization localization: String) -> Bundle? {
        if let cached = bundleCache.bundle(for: localization) {
            return cached
        }
        guard
            let matched = matchingLocalization(for: localization),
            let url = resourcesBundle.url(forResource: matched, withExtension: "lproj"),
            let bundle = Bundle(url: url)
        else {
            return nil
        }
        bundleCache.store(bundle, for: localization)
        if matched != localization {
            bundleCache.store(bundle, for: matched)
        }
        return bundle
    }

    private static func localizedBundle(for candidates: [String]) -> Bundle? {
        for candidate in candidates {
            if let bundle = localizedBundle(forLocalization: candidate) {
                return bundle
            }
        }

        return nil
    }

    private static let resourcesBundle: Bundle = .appResources
}

private final class LocalizationBundleCache: @unchecked Sendable {
    private let lock = NSLock()
    private var bundles: [String: Bundle] = [:]

    func bundle(for localization: String) -> Bundle? {
        lock.lock()
        defer { lock.unlock() }
        return bundles[localization]
    }

    func store(_ bundle: Bundle, for localization: String) {
        lock.lock()
        defer { lock.unlock() }
        bundles[localization] = bundle
    }
}

private final class PreferredLanguagesOverrideStore: @unchecked Sendable {
    private let lock = NSLock()
    private var languages: [String]?

    func set(_ languages: [String]?) {
        lock.lock()
        defer { lock.unlock() }

        self.languages = languages
    }

    func snapshot() -> [String]? {
        lock.lock()
        defer { lock.unlock() }

        return languages
    }
}
