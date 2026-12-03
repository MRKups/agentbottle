import Foundation
import Testing

@Suite struct AppReleaseCheckerTests {
    @Test(arguments: ["v0.1.10", "0.1.10"])
    func newerVersionUsesNumericComparisonAndPublicGitHubEndpoint(tag: String) async throws {
        let outcome = try await check(data: release(tag: tag), installedVersion: "0.1.9")
        #expect(outcome == .updateAvailable(version: "0.1.10"))
    }

    @Test(arguments: ["v0.1.10", "v0.1.9"])
    func equalOrOlderVersionsDoNotOfferUpdates(tag: String) async throws {
        let outcome = try await check(data: release(tag: tag), installedVersion: "0.1.10")
        #expect(outcome == .upToDate)
    }

    @Test(arguments: [true, false])
    func draftOrPrereleaseDoesNotOfferUpdates(draft: Bool) async throws {
        let outcome = try await check(data: release(tag: "v1.0.0", draft: draft, prerelease: !draft))
        #expect(outcome == .noPublishedRelease)
    }

    @Test(arguments: ["v0.2", "v00.2.0", "v0.2.0-beta.1"])
    func nonReleaseTagsCannotTriggerAnUpdate(tag: String) async {
        let data = release(tag: tag)
        await #expect(throws: AppReleaseChecker.CheckError.invalidRelease) {
            try await check(data: data)
        }
    }

    @Test func invalidJSONIsReportedAsAReleaseError() async {
        await #expect(throws: AppReleaseChecker.CheckError.invalidRelease) {
            try await check(data: Data("not JSON".utf8))
        }
    }

    @Test(arguments: [403, 404, 429, 503])
    func distinguishesAnUnpublishedReleaseFromGitHubFailures(status: Int) async throws {
        if status == 404 {
            #expect(try await check(data: Data(), status: status) == .noPublishedRelease)
            return
        }
        await #expect(throws: AppReleaseChecker.CheckError.httpFailure(status)) {
            try await check(data: Data(), status: status)
        }
    }

    @Test func connectionFailureOffersRetryGuidance() async {
        let checker = AppReleaseChecker { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: AppReleaseChecker.CheckError.networkUnavailable) {
            try await checker.checkForUpdate(installedVersion: "0.1.0")
        }
        #expect(AppReleaseChecker.CheckError.networkUnavailable.recoverySuggestion?.isEmpty == false)
    }

    @Test func invalidInstalledVersionDoesNotContactGitHub() async {
        await confirmation("no GitHub request without a version", expectedCount: 0) { requested in
            let checker = AppReleaseChecker { _ in
                requested()
                return (Data(), 200)
            }
            await #expect(throws: AppReleaseChecker.CheckError.unknownInstalledVersion) {
                try await checker.checkForUpdate(installedVersion: "unknown")
            }
        }
    }

    private func check(
        data: Data,
        status: Int = 200,
        installedVersion: String = "0.1.0"
    ) async throws -> AppReleaseChecker.Outcome {
        try await confirmation("one request for the latest public release") { requested in
            let checker = AppReleaseChecker { request in
                requested()
                #expect(request.url?.absoluteString == "https://api.github.com/repos/MRKups/agentbottle/releases/latest")
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
                return (data, status)
            }
            return try await checker.checkForUpdate(installedVersion: installedVersion)
        }
    }

    private func release(tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
        Data(#"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease)}"#.utf8)
    }
}
