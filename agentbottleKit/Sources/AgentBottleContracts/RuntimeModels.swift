import Foundation

public struct ContainerRuntimeVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public static let minimum = ContainerRuntimeVersion(major: 1, minor: 7, patch: 0)

    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(parsing string: String) {
        let components = string.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3,
              components.allSatisfy({ component in
                  !component.isEmpty && component.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
              }),
              let major = Int(components[0]),
              let minor = Int(components[1]),
              let patch = Int(components[2]),
              major >= 0,
              minor >= 0,
              patch >= 0
        else {
            return nil
        }

        self.init(major: major, minor: minor, patch: patch)
    }

    public static func parse(in output: String) -> ContainerRuntimeVersion? {
        output
            .split(whereSeparator: { $0.isWhitespace })
            .lazy
            .compactMap { ContainerRuntimeVersion(parsing: String($0)) }
            .first
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }
}

public enum ContainerRuntimeInstallationSource: Sendable, Hashable {
    case homebrew
    case installerPackage
    case unknown

    public var displayName: String {
        switch self {
        case .homebrew:
            "Homebrew"
        case .installerPackage:
            "Apple Installer"
        case .unknown:
            "Custom installation"
        }
    }
}

public struct ContainerRuntimeUnsupportedVersion: Sendable, Hashable {
    public let executableURL: URL
    public let installedVersion: ContainerRuntimeVersion
    public let minimumVersion: ContainerRuntimeVersion
    public let installationSource: ContainerRuntimeInstallationSource
    public let alternateInstallations: [URL]

    public init(
        executableURL: URL,
        installedVersion: ContainerRuntimeVersion,
        minimumVersion: ContainerRuntimeVersion,
        installationSource: ContainerRuntimeInstallationSource = .unknown,
        alternateInstallations: [URL] = []
    ) {
        self.executableURL = executableURL
        self.installedVersion = installedVersion
        self.minimumVersion = minimumVersion
        self.installationSource = installationSource
        self.alternateInstallations = alternateInstallations
    }
}

public struct ContainerRuntimeUpgradeGuidance: Sendable, Hashable {
    public static let latestReleaseURLString = "https://github.com/apple/container/releases/latest"
    public static let releasesURLString = "https://github.com/apple/container/releases"
    public static let serviceRestartCommand = "container system stop && container system start"
    public static let homebrewInstallCommand = "brew install container"
    public static let homebrewUpgradeCommand = "container system stop && brew upgrade container && container system start"

    public let source: ContainerRuntimeInstallationSource
    public let terminalCommand: String?
    public let terminalCommandLabel: String?
    public let summary: String

    public init(
        source: ContainerRuntimeInstallationSource,
        terminalCommand: String?,
        terminalCommandLabel: String?,
        summary: String
    ) {
        self.source = source
        self.terminalCommand = terminalCommand
        self.terminalCommandLabel = terminalCommandLabel
        self.summary = summary
    }

    public static func forUpgrade(
        source: ContainerRuntimeInstallationSource,
        minimumVersion: ContainerRuntimeVersion = .minimum
    ) -> Self {
        switch source {
        case .homebrew:
            return Self(
                source: source,
                terminalCommand: Self.homebrewUpgradeCommand,
                terminalCommandLabel: "Copy Upgrade Command",
                summary: "Homebrew upgrade"
            )
        case .installerPackage:
            return Self(
                source: source,
                terminalCommand: nil,
                terminalCommandLabel: nil,
                summary: "Apple Installer package"
            )
        case .unknown:
            return Self(
                source: source,
                terminalCommand: nil,
                terminalCommandLabel: nil,
                summary: "Requires \(minimumVersion)+"
            )
        }
    }
}

public struct ContainerRuntime: Sendable, Hashable {
    public static let supportedExecutablePaths = [
        "/opt/homebrew/bin/container",
        "/opt/homebrew/opt/container/bin/container",
        "/usr/local/bin/container",
        "/usr/local/opt/container/bin/container",
    ]

    public let executableURL: URL
    public let version: ContainerRuntimeVersion
    public let installationSource: ContainerRuntimeInstallationSource
    public let alternateInstallations: [URL]

    public init(
        executableURL: URL,
        version: ContainerRuntimeVersion,
        installationSource: ContainerRuntimeInstallationSource = .unknown,
        alternateInstallations: [URL] = []
    ) {
        self.executableURL = executableURL
        self.version = version
        self.installationSource = installationSource
        self.alternateInstallations = alternateInstallations
    }
}

public enum ContainerRuntimeResolutionError: Error, Sendable, Equatable {
    case notFound(candidates: [String])
    case versionCommandFailed(path: String, reason: String)
    case invalidVersion(path: String, output: String)
    case unsupportedVersion(ContainerRuntimeUnsupportedVersion)
}

public struct ContainerRuntimeReleaseInfo: Sendable, Hashable {
    public let version: ContainerRuntimeVersion
    public let releasePageURL: URL
    public let signedInstallerURL: URL?

    public init(
        version: ContainerRuntimeVersion,
        releasePageURL: URL,
        signedInstallerURL: URL?
    ) {
        self.version = version
        self.releasePageURL = releasePageURL
        self.signedInstallerURL = signedInstallerURL
    }
}

public enum ContainerRuntimeReleaseCheckResult: Sendable, Hashable {
    case upToDate(ContainerRuntimeReleaseInfo)
    case updateAvailable(ContainerRuntimeReleaseInfo)
    case unavailable
}

public enum ContainerDeleteResult: Sendable, Equatable {
    case deleted
    case alreadyGone
}

public enum ContainerImageDeleteResult: Sendable, Equatable {
    case deleted
    case alreadyGone
}

public struct ContainerRuntimeInfo: Sendable, Equatable {
    public let name: String
    public let state: Workspace.WorkspaceState
    public let workspaceLabel: String?
    public let imageReference: String?
    public let incarnation: String?

    public init(
        name: String,
        state: Workspace.WorkspaceState,
        workspaceLabel: String? = nil,
        imageReference: String? = nil,
        incarnation: String? = nil
    ) {
        self.name = name
        self.state = state
        self.workspaceLabel = workspaceLabel
        self.imageReference = imageReference
        self.incarnation = incarnation
    }

    public var identity: ContainerInstanceIdentity {
        ContainerInstanceIdentity(
            name: name, workspaceLabel: workspaceLabel, imageReference: imageReference, incarnation: incarnation
        )
    }

    public func belongs(to workspace: Workspace) -> Bool {
        belongs(to: workspace, containerID: workspace.containerName)
    }

    package func belongs(to workspace: Workspace, containerID: String) -> Bool {
        guard name == containerID else { return false }
        if let workspaceLabel {
            return UUID(uuidString: workspaceLabel) == workspace.id
        }
        // Earlier Workspaces retain the full generated reference in their configuration.
        let expectedImage = CapturedWorkspaceTemplate.generatedImageReference(
            toolID: workspace.recipeID, workspaceID: workspace.id
        )
        return imageReference == expectedImage || imageReference == "docker.io/\(expectedImage)"
    }
}

/// Identifies an observed container across a delayed terminal launch or cleanup.
public struct ContainerInstanceIdentity: Codable, Hashable, Sendable {
    public let name: String
    public let workspaceLabel: String?
    public let imageReference: String?
    public let incarnation: String?

    public var canVerifyInstance: Bool {
        incarnation.map { !$0.isEmpty } == true && (workspaceLabel != nil || imageReference != nil)
    }
}

/// The fields shared by Apple's JSON inventory and `container inspect`.
public struct ContainerInspection: Decodable, Sendable {
    public let id: String
    public let status: Status
    private let configuration: Configuration?

    public var identity: ContainerInstanceIdentity {
        let labels = configuration?.labels
        let incarnation = labels?[AppConstants.containerInstanceLabel] ?? configuration?.creationDate?.identity
        return ContainerInstanceIdentity(
            name: id,
            workspaceLabel: labels?[AppConstants.workspaceIDLabel],
            imageReference: configuration?.image?.reference,
            incarnation: incarnation
        )
    }

    public struct Status: Decodable, Sendable {
        public let state: String
    }

    private struct Configuration: Decodable, Sendable {
        let labels: [String: String]?
        let image: Image?
        let creationDate: CreationDate?
    }

    private struct Image: Decodable, Sendable {
        let reference: String
    }

    private struct CreationDate: Decodable, Sendable {
        let identity: String

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            do {
                identity = "created:\(try value.decode(Double.self))"
            } catch DecodingError.typeMismatch {
                identity = "created:\(try value.decode(String.self))"
            }
        }
    }
}
