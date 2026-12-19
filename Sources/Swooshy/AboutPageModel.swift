import Foundation

enum AboutUpdateState: Equatable, Sendable {
    case manualCheck
    case checking
    case upToDate
    case updateAvailable
    case sourceBuild
    case checkFailed
}

struct AboutPageModel: Equatable, Sendable {
    static let appName = "Swooshy"
    static let repositoryURL = githubURL()
    static let latestReleaseAPIURL = apiURL(path: "/releases/latest")
    static let latestReleaseURL = githubURL(path: "/releases/latest")
    static let licenseURL = githubURL(path: "/blob/main/LICENSE")
    static let attributionURL = githubURL(path: "/blob/main/ATTRIBUTION.md")

    let appName: String
    let currentVersion: String?
    let versionText: String
    let updateState: AboutUpdateState
    let repositoryURL: URL
    let latestReleaseURL: URL
    let licenseURL: URL
    let attributionURL: URL

    init(
        shortVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        buildVersion: String? = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
        previewUpdateAvailable: Bool = false
    ) {
        self.appName = Self.appName
        self.currentVersion = Self.normalizedVersion(shortVersion)
        self.versionText = Self.versionText(shortVersion: shortVersion, buildVersion: buildVersion)
        self.updateState = previewUpdateAvailable ? .updateAvailable : .manualCheck
        self.repositoryURL = Self.repositoryURL
        self.latestReleaseURL = Self.latestReleaseURL
        self.licenseURL = Self.licenseURL
        self.attributionURL = Self.attributionURL
    }

    static func versionText(
        shortVersion: String?,
        buildVersion: String?,
        preferredLanguages: [String]? = nil
    ) -> String {
        let shortVersion = shortVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVersion = buildVersion?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let shortVersion, shortVersion.isEmpty == false else {
            return L10n.string(
                "about.version.development_build",
                preferredLanguages: preferredLanguages
            )
        }

        guard
            let buildVersion,
            buildVersion.isEmpty == false,
            buildVersion != shortVersion
        else {
            return shortVersion
        }

        return "\(shortVersion) (\(buildVersion))"
    }

    static func updateState(currentVersion: String?, latestReleaseTag: String) -> AboutUpdateState {
        guard let latestVersion = ComparableVersion(latestReleaseTag) else {
            return .checkFailed
        }

        guard
            let currentVersion,
            let currentVersion = ComparableVersion(currentVersion)
        else {
            return .sourceBuild
        }

        return latestVersion > currentVersion ? .updateAvailable : .upToDate
    }

    static func canCompareCurrentVersion(_ currentVersion: String?) -> Bool {
        guard let currentVersion else {
            return false
        }

        return ComparableVersion(currentVersion) != nil
    }

    private static func normalizedVersion(_ version: String?) -> String? {
        let version = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let version, version.isEmpty == false else {
            return nil
        }

        return version
    }

    private static func githubURL(path: String = "") -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/xiamiyu123/Swooshy\(path)"
        guard let url = components.url else {
            preconditionFailure("Invalid Swooshy GitHub URL")
        }
        return url
    }

    private static func apiURL(path: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/xiamiyu123/Swooshy\(path)"
        guard let url = components.url else {
            preconditionFailure("Invalid Swooshy GitHub API URL")
        }
        return url
    }
}

enum AboutUpdateChecker {
    static func checkLatestRelease(
        currentVersion: String?,
        dataForRequest: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            try await URLSession.shared.data(for: request)
        }
    ) async -> AboutUpdateState {
        guard AboutPageModel.canCompareCurrentVersion(currentVersion) else {
            return .sourceBuild
        }

        do {
            var request = URLRequest(url: AboutPageModel.latestReleaseAPIURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 15
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Swooshy", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await dataForRequest(request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return .checkFailed
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            return AboutPageModel.updateState(
                currentVersion: currentVersion,
                latestReleaseTag: release.tagName
            )
        } catch {
            return .checkFailed
        }
    }
}

private struct GitHubRelease: Decodable {
    let tagName: String

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
    }
}

private struct ComparableVersion: Comparable {
    private let components: [Int]
    private let prerelease: [Substring]

    init?(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutPrefix = trimmed.dropFirst(trimmed.first?.lowercased() == "v" ? 1 : 0)
        let withoutBuild = withoutPrefix.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = parts.first ?? ""
        let segments = core.split(separator: ".", omittingEmptySubsequences: false)
        let components = segments.compactMap { segment -> Int? in
            guard Self.isASCIIDigits(segment), let number = Int(segment) else { return nil }
            return number
        }

        guard !components.isEmpty, components.count == segments.count else {
            return nil
        }

        self.components = components
        if parts.count > 1 {
            let prereleaseRaw = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard prereleaseRaw.allSatisfy({ !$0.isEmpty }) else { return nil }
            self.prerelease = prereleaseRaw
        } else {
            self.prerelease = []
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        for index in 0 ..< max(lhs.components.count, rhs.components.count) {
            let left = lhs.components.indices.contains(index) ? lhs.components[index] : 0
            let right = rhs.components.indices.contains(index) ? rhs.components[index] : 0

            if left != right {
                return left < right
            }
        }

        if lhs.prerelease.isEmpty != rhs.prerelease.isEmpty {
            return !lhs.prerelease.isEmpty
        }

        for index in 0 ..< min(lhs.prerelease.count, rhs.prerelease.count) {
            let left = lhs.prerelease[index]
            let right = rhs.prerelease[index]
            if left == right { continue }
            let leftNum = isASCIIDigits(left) ? Int(left) : nil
            let rightNum = isASCIIDigits(right) ? Int(right) : nil
            if let leftNum, let rightNum {
                return leftNum < rightNum
            }
            if leftNum != nil { return true }
            if rightNum != nil { return false }
            return left < right
        }

        return lhs.prerelease.count < rhs.prerelease.count
    }

    private static func isASCIIDigits(_ value: Substring) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
