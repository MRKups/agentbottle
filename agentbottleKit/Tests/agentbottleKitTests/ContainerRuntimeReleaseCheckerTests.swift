import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct ContainerRuntimeReleaseCheckerTests {
    @Test(arguments: [
        ("v1.7.1", "container-1.7.1-installer-signed.pkg", "https://objects.githubusercontent.com/apple/container/container-1.7.1-installer-signed.pkg", 0),
        ("1.7.1", "container-installer-signed.pkg", "https://github.com/apple/container/releases/download/1.7.1/container-installer-signed.pkg", 1),
    ])
    func comparesVersionsAndSelectsTheSignedInstaller(
        tag: String, assetName: String, installerURL: String, installedPatch: Int
    ) async throws {
        let json = """
        {
          "tag_name": "\(tag)",
          "html_url": "https://github.com/apple/container/releases/tag/1.7.1",
          "assets": [
            {
              "name": "container-installer-unsigned.pkg",
              "browser_download_url": "https://github.com/apple/container/releases/download/1.7.1/container-installer-unsigned.pkg"
            },
            {
              "name": "\(assetName)",
              "browser_download_url": "\(installerURL)"
            }
          ]
        }
        """
        let checker = ContainerRuntimeReleaseChecker { url in
            #expect(url.absoluteString == "https://api.github.com/repos/apple/container/releases/latest")
            return (Data(json.utf8), 200)
        }

        let result = await checker.checkForUpdate(
            installedVersion: ContainerRuntimeVersion(major: 1, minor: 7, patch: installedPatch)
        )

        let expectedPage = try #require(URL(string: "https://github.com/apple/container/releases/tag/1.7.1"))
        let expectedInstaller = try #require(URL(string: installerURL))
        let release = ContainerRuntimeReleaseInfo(
            version: ContainerRuntimeVersion(major: 1, minor: 7, patch: 1),
            releasePageURL: expectedPage,
            signedInstallerURL: expectedInstaller
        )
        let expected: ContainerRuntimeReleaseCheckResult = installedPatch == 0 ? .updateAvailable(release) : .upToDate(release)
        #expect(result == expected)
    }

    @Test(arguments: [
        ("http://objects.githubusercontent.com/apple/container/installer.pkg", "http://github.com/apple/container/releases/tag/1.7.1"),
        ("https://example.com/installer.pkg", "https://example.com/release"),
    ])
    func dropsUntrustedAssetURLAndRejectsUntrustedReleasePage(assetURL: String, pageURL: String) async throws {
        let untrustedAssetJSON = """
        {
          "tag_name": "1.7.1",
          "html_url": "https://github.com/apple/container/releases/tag/1.7.1",
          "assets": [
            {
              "name": "container-installer-signed.pkg",
              "browser_download_url": "\(assetURL)"
            }
          ]
        }
        """
        let assetChecker = ContainerRuntimeReleaseChecker { _ in
            (Data(untrustedAssetJSON.utf8), 200)
        }
        let assetResult = await assetChecker.checkForUpdate(installedVersion: ContainerRuntimeVersion(major: 1, minor: 2, patch: 2))
        let expectedPage = try #require(URL(string: "https://github.com/apple/container/releases/tag/1.7.1"))
        #expect(assetResult == .updateAvailable(ContainerRuntimeReleaseInfo(
            version: ContainerRuntimeVersion(major: 1, minor: 7, patch: 1),
            releasePageURL: expectedPage,
            signedInstallerURL: nil
        )))

        let untrustedPageJSON = """
        {
          "tag_name": "1.7.1",
          "html_url": "\(pageURL)",
          "assets": []
        }
        """
        let pageChecker = ContainerRuntimeReleaseChecker { _ in
            (Data(untrustedPageJSON.utf8), 200)
        }
        let pageResult = await pageChecker.checkForUpdate(installedVersion: ContainerRuntimeVersion(major: 1, minor: 2, patch: 2))
        #expect(pageResult == .unavailable)
    }

    @Test func returnsUnavailableOnHTTPErrorInvalidJSONOrTransportError() async {
        let httpErrorChecker = ContainerRuntimeReleaseChecker { _ in
            (Data(#"{"tag_name":"1.7.1","html_url":"https://github.com/apple/container/releases/tag/1.7.1","assets":[]}"#.utf8), 403)
        }
        #expect(await httpErrorChecker.checkForUpdate(installedVersion: .minimum) == .unavailable)

        let badJSONChecker = ContainerRuntimeReleaseChecker { _ in
            (Data("not json".utf8), 200)
        }
        #expect(await badJSONChecker.checkForUpdate(installedVersion: .minimum) == .unavailable)

        let transportErrorChecker = ContainerRuntimeReleaseChecker { _ in
            throw URLError(.notConnectedToInternet)
        }
        #expect(await transportErrorChecker.checkForUpdate(installedVersion: .minimum) == .unavailable)
    }
}
