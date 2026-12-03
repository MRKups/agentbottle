import AgentBottleContracts
import Foundation
import OSLog

/// Checks Apple's official GitHub releases feed for newer container CLI versions on explicit user request.
public struct ContainerRuntimeReleaseChecker: RuntimeReleaseCheckingPort, Sendable {
    public typealias FetchData = @Sendable (URL) async throws -> (Data, Int)

    private static let latestReleaseAPIURLString = "https://api.github.com/repos/apple/container/releases/latest"
    private static let allowedAssetHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    private let fetchData: FetchData
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ContainerRuntimeReleaseChecker")

    public init() {
        fetchData = Self.liveFetchData
    }

    public init(fetchData: @escaping FetchData) {
        self.fetchData = fetchData
    }

    public func checkForUpdate(installedVersion: ContainerRuntimeVersion) async -> ContainerRuntimeReleaseCheckResult {
        logger.info("[app] app: checking latest container runtime release")

        guard let apiURL = URL(string: Self.latestReleaseAPIURLString) else {
            logger.error("[app] app: checking latest container runtime release failed: invalid API URL")
            return .unavailable
        }

        let data: Data
        let statusCode: Int
        do {
            (data, statusCode) = try await fetchData(apiURL)
        } catch is CancellationError {
            logger.info("[app] app: checking latest container runtime release cancelled")
            return .unavailable
        } catch {
            logger.error("[app] app: checking latest container runtime release failed: \(error.localizedDescription)")
            return .unavailable
        }

        guard statusCode == 200 else {
            logger.error("[app] app: checking latest container runtime release failed: HTTP \(statusCode)")
            return .unavailable
        }

        let response: LatestReleaseResponse
        do {
            response = try JSONDecoder().decode(LatestReleaseResponse.self, from: data)
        } catch {
            logger.error("[app] app: checking latest container runtime release failed: invalid response")
            return .unavailable
        }

        let normalizedTag = response.tagName.hasPrefix("v")
            ? String(response.tagName.dropFirst())
            : response.tagName
        guard let latestVersion = ContainerRuntimeVersion(parsing: normalizedTag),
              let releasePageURL = Self.validatedGitHubURL(from: response.htmlURL) else {
            logger.error("[app] app: checking latest container runtime release failed: invalid release metadata")
            return .unavailable
        }

        let expectedPrimaryAsset = "container-installer-signed.pkg"
        let expectedVersionedAsset = "container-\(latestVersion)-installer-signed.pkg"
        let signedInstallerURL = response.assets
            .first { $0.name == expectedPrimaryAsset || $0.name == expectedVersionedAsset }
            .flatMap { Self.validatedAssetURL(from: $0.browserDownloadURL) }

        let info = ContainerRuntimeReleaseInfo(
            version: latestVersion,
            releasePageURL: releasePageURL,
            signedInstallerURL: signedInstallerURL
        )

        logger.info("[app] app: checked latest container runtime release (\(latestVersion))")
        if latestVersion > installedVersion {
            return .updateAvailable(info)
        }
        return .upToDate(info)
    }

    private static func liveFetchData(url: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("agentBottle", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, statusCode)
    }

    private static func validatedGitHubURL(from string: String) -> URL? {
        guard let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return nil
        }
        return url
    }

    private static func validatedAssetURL(from string: String) -> URL? {
        guard let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedAssetHosts.contains(host) else {
            return nil
        }
        return url
    }
}

private struct LatestReleaseResponse: Decodable {
    let tagName: String
    let htmlURL: String
    let assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case assets
    }

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: String

        private enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }
}
