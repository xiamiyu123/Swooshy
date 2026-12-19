import Foundation
import Testing
@testable import Swooshy

struct AboutPageModelTests {
    @Test
    func versionTextUsesShortVersionWhenBuildMatches() {
        #expect(
            AboutPageModel.versionText(
                shortVersion: "2.6.11",
                buildVersion: "2.6.11"
            ) == "2.6.11"
        )
    }

    @Test
    func versionTextIncludesDifferentBuildVersion() {
        #expect(
            AboutPageModel.versionText(
                shortVersion: "2.6.11",
                buildVersion: "42"
            ) == "2.6.11 (42)"
        )
    }

    @Test
    func versionTextFallsBackForDevelopmentBuilds() {
        #expect(
            AboutPageModel.versionText(
                shortVersion: nil,
                buildVersion: nil,
                preferredLanguages: ["en"]
            ) == "Development Build"
        )
        #expect(
            AboutPageModel.versionText(
                shortVersion: " ",
                buildVersion: "42",
                preferredLanguages: ["zh-Hans"]
            ) == "开发构建"
        )
    }

    @Test
    func linksPointToProjectPages() {
        let model = AboutPageModel(shortVersion: "2.6.11", buildVersion: "2.6.11")

        #expect(model.repositoryURL.absoluteString == "https://github.com/xiamiyu123/Swooshy")
        #expect(model.currentVersion == "2.6.11")
        #expect(AboutPageModel.latestReleaseAPIURL.absoluteString == "https://api.github.com/repos/xiamiyu123/Swooshy/releases/latest")
        #expect(model.latestReleaseURL.absoluteString == "https://github.com/xiamiyu123/Swooshy/releases/latest")
        #expect(model.licenseURL.absoluteString == "https://github.com/xiamiyu123/Swooshy/blob/main/LICENSE")
        #expect(model.attributionURL.absoluteString == "https://github.com/xiamiyu123/Swooshy/blob/main/ATTRIBUTION.md")
    }

    @Test
    func previewUpdateAvailableUsesUpdateAvailableState() {
        #expect(AboutPageModel(previewUpdateAvailable: false).updateState == .manualCheck)
        #expect(AboutPageModel(previewUpdateAvailable: true).updateState == .updateAvailable)
    }

    @Test
    func updateStateComparesVersionTags() {
        #expect(
            AboutPageModel.updateState(
                currentVersion: "2.6.11",
                latestReleaseTag: "v2.6.12"
            ) == .updateAvailable
        )
        #expect(
            AboutPageModel.updateState(
                currentVersion: "2.6.11",
                latestReleaseTag: "v2.6.11"
            ) == .upToDate
        )
        #expect(
            AboutPageModel.updateState(
                currentVersion: "2.7.0",
                latestReleaseTag: "v2.6.12"
            ) == .upToDate
        )
        #expect(
            AboutPageModel.updateState(
                currentVersion: nil,
                latestReleaseTag: "v2.6.12"
            ) == .sourceBuild
        )
        #expect(
            AboutPageModel.updateState(
                currentVersion: "2.6.x",
                latestReleaseTag: "v2.6.12"
            ) == .sourceBuild
        )
        #expect(
            AboutPageModel.updateState(
                currentVersion: "2.6.11",
                latestReleaseTag: "latest"
            ) == .checkFailed
        )
    }

    @Test
    func sourceBuildCheckSkipsReleaseRequest() async {
        for currentVersion in [String?.none, "2.6.x"] {
            let state = await AboutUpdateChecker.checkLatestRelease(currentVersion: currentVersion) { _ in
                Issue.record("Source builds should not request the latest release before reporting sourceBuild.")
                return (
                    Data(#"{"tag_name":"v2.6.12"}"#.utf8),
                    HTTPURLResponse(
                        url: AboutPageModel.latestReleaseAPIURL,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )!
                )
            }

            #expect(state == .sourceBuild)
        }
    }

    @Test
    func updateStateHandlesSemVerPrereleaseBuildMetadataAndInvalidStrings() {
        #expect(
            AboutPageModel.updateState(currentVersion: "1.2.0-beta.1", latestReleaseTag: "v1.2.0")
                == .updateAvailable
        )
        #expect(
            AboutPageModel.updateState(currentVersion: "1.2.0-beta.1", latestReleaseTag: "v1.2.0-beta.2")
                == .updateAvailable
        )
        #expect(
            AboutPageModel.updateState(currentVersion: "1.2.0-beta.2", latestReleaseTag: "v1.2.0-beta.1")
                == .upToDate
        )
        #expect(
            AboutPageModel.updateState(currentVersion: "1.2.0+build.5", latestReleaseTag: "v1.2.0")
                == .upToDate
        )
        #expect(
            AboutPageModel.updateState(currentVersion: "1.2.0", latestReleaseTag: "v1.2.0+build.5")
                == .upToDate
        )
        #expect(
            AboutPageModel.updateState(currentVersion: "1..2", latestReleaseTag: "v1.2.0")
                == .sourceBuild
        )
        #expect(
            AboutPageModel.updateState(currentVersion: "1.2.0", latestReleaseTag: "v1..2")
                == .checkFailed
        )
        for invalid in ["+1.0.0", "-0.0.0", "1.+2.0", "v+1.0.0"] {
            #expect(
                AboutPageModel.updateState(currentVersion: invalid, latestReleaseTag: "v1.2.0")
                    == .sourceBuild
            )
            #expect(
                AboutPageModel.updateState(currentVersion: "1.2.0", latestReleaseTag: invalid)
                    == .checkFailed
            )
        }
    }
}
