import AgentBottleContracts
import Foundation
import OSLog

nonisolated struct AppReleaseChecker: Sendable {
    typealias FetchData = @Sendable (URLRequest) async throws -> (Data, Int)

    enum Outcome: Equatable, Sendable {
        case upToDate
        case updateAvailable(version: String)
        case noPublishedRelease
    }

    enum CheckError: LocalizedError, Equatable, Sendable {
        case unknownInstalledVersion
        case networkUnavailable
        case httpFailure(Int)
        case invalidRelease
        case cancelled

        var errorDescription: String? {
            switch self {
            case .unknownInstalledVersion: "Could not read the installed version."
            case .networkUnavailable: "Could not reach GitHub."
            case .httpFailure: "GitHub could not check for updates."
            case .invalidRelease: "Could not read the latest release on GitHub."
            case .cancelled: nil
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .unknownInstalledVersion, .invalidRelease: "Open GitHub Releases to check manually."
            case .networkUnavailable: "Check your internet connection and try again."
            case .httpFailure: "Try again later or open GitHub Releases."
            case .cancelled: nil
            }
        }
    }

    private static let repository = "MRKups/agentbottle"
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
    static let releasesPageURLString = "https://github.com/\(repository)/releases"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    private let fetchData: FetchData
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "AppReleaseChecker")

    init() {
        fetchData = Self.fetchFromGitHub
    }

    init(fetchData: @escaping FetchData) {
        self.fetchData = fetchData
    }

    @concurrent
    func checkForUpdate(installedVersion: String) async throws(CheckError) -> Outcome {
        logger.info("[action] app: checking for an agentBottle update")
        do {
            let outcome = try await fetchLatestRelease(installedVersion: installedVersion)
            switch outcome {
            case .upToDate:
                logger.info("[app] app: no newer agentBottle release")
            case .updateAvailable(let version):
                logger.info("[app] app: agentBottle \(version, privacy: .public) is available")
            case .noPublishedRelease:
                logger.info("[app] app: no published agentBottle release found")
            }
            return outcome
        } catch {
            if error == .cancelled {
                logger.info("[app] app: agentBottle update check cancelled")
            } else {
                logger.error("[app] app: agentBottle update check failed: \(String(describing: error), privacy: .public)")
            }
            throw error
        }
    }

    private func fetchLatestRelease(installedVersion: String) async throws(CheckError) -> Outcome {
        guard !Task.isCancelled else { throw .cancelled }
        guard let installed = Version(marketingVersion: installedVersion) else {
            throw .unknownInstalledVersion
        }
        guard let url = Self.latestReleaseAPI else { throw .invalidRelease }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("agentBottle", forHTTPHeaderField: "User-Agent")

        let data: Data
        let status: Int
        do {
            (data, status) = try await fetchData(request)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw .cancelled
            }
            throw .networkUnavailable
        }
        guard !Task.isCancelled else { throw .cancelled }
        if status == 404 {
            return .noPublishedRelease
        }
        guard status == 200 else { throw .httpFailure(status) }

        let release: LatestRelease
        do {
            release = try JSONDecoder().decode(LatestRelease.self, from: data)
        } catch {
            throw .invalidRelease
        }
        guard !release.draft, !release.prerelease else { return .noPublishedRelease }
        let tag = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        guard let latest = Version(marketingVersion: tag),
              tag == "\(latest.major).\(latest.minor).\(latest.patch)" else {
            throw .invalidRelease
        }

        return latest > installed ? .updateAvailable(version: tag) : .upToDate
    }

    private static func fetchFromGitHub(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private struct LatestRelease: Decodable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool

        private enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case draft
            case prerelease
        }
    }

    private struct Version: Comparable {
        let major: Int
        let minor: Int
        let patch: Int

        init?(marketingVersion: String) {
            let parts = marketingVersion.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part in
                part.allSatisfy(\.isNumber) ? Int(part) : nil
            }
            guard (1...3).contains(parts.count), numbers.count == parts.count else { return nil }
            major = numbers[0]
            minor = numbers.count > 1 ? numbers[1] : 0
            patch = numbers.count > 2 ? numbers[2] : 0
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
    }
}
