import Foundation

public struct LocalRecipeDraft: Sendable, Equatable {
    public let name: String
    public let executable: String
    public let script: String
    public let detectionCommand: String?

    public init(name: String, executable: String, script: String, detectionCommand: String? = nil) {
        self.name = name
        self.executable = executable
        self.script = script
        self.detectionCommand = detectionCommand
    }
}

public struct BuildRecipe: Sendable, Identifiable, Hashable {
    public static let projectMountPoint = "/workspace"
    public let id: String
    public let metadata: RecipeMetadata
    public let build: RecipeBuild
    public let launch: [String]
    public let resources: RecipeResources
    public let versionCommand: [String]?
    public let detectionCommand: String?

    public var isLocal: Bool { id.hasPrefix("local-") }

    public init(
        id: String,
        metadata: RecipeMetadata,
        build: RecipeBuild,
        launch: [String],
        resources: RecipeResources = .standard(),
        versionCommand: [String]? = nil,
        detectionCommand: String? = nil
    ) {
        self.id = id
        self.metadata = metadata
        self.build = build
        self.launch = launch
        self.resources = resources
        self.versionCommand = versionCommand
        self.detectionCommand = detectionCommand
    }

    public static func isValidID(_ value: String) -> Bool {
        isSingleLine(value, limit: 63)
            && value.range(of: "^[a-z0-9]+(?:-[a-z0-9]+)*$", options: .regularExpression) != nil
    }

    public static func isLaunchExecutable(_ value: String) -> Bool {
        isSingleLine(value, limit: 1_024)
            && value.range(of: "^[A-Za-z0-9_/][A-Za-z0-9_./+-]*$", options: .regularExpression) != nil
            && (value.hasPrefix("/") || !value.contains("/"))
            && !value.hasSuffix("/")
    }

    public static func isValidDetectionCommand(_ value: String) -> Bool {
        isSingleLine(value, limit: 4_096)
    }

    public var isValid: Bool {
        Self.isValidID(id)
            && Self.isSingleLine(metadata.name, limit: 128)
            && build.isValid
            && (launch.first.map(Self.isLaunchExecutable) ?? false)
            && Self.areValidArguments(launch)
            && (versionCommand.map(Self.areValidArguments) ?? true)
            && (detectionCommand.map(Self.isValidDetectionCommand) ?? true)
    }

    static func areValidArguments(_ arguments: [String]) -> Bool {
        (1...32).contains(arguments.count) && arguments.allSatisfy { isSingleLine($0, limit: 8_192) }
    }

    static func isSingleLine(_ value: String, limit: Int, allowEmpty: Bool = false) -> Bool {
        (allowEmpty || !value.isEmpty) && value.utf8.count <= limit
            && !value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}

public struct RecipeMetadata: Sendable, Hashable {
    public let name: String
    public let summary: String
    public let description: String?
    public let icon: String?
    public let iconTint: String?
    public let projectURL: String?
    public let sourceRepoURL: String?
    public let docsURL: String?

    public init(
        name: String,
        summary: String,
        description: String? = nil,
        icon: String? = nil,
        iconTint: String? = nil,
        projectURL: String? = nil,
        sourceRepoURL: String? = nil,
        docsURL: String? = nil
    ) {
        self.name = name
        self.summary = summary
        self.description = description
        self.icon = icon
        self.iconTint = iconTint
        self.projectURL = projectURL
        self.sourceRepoURL = sourceRepoURL
        self.docsURL = docsURL
    }
}

public struct RecipeBuild: Codable, Sendable, Hashable {
    public static let ubuntuImage = "ubuntu:26.04"
    public static let maximumScriptBytes = 512 * 1_024

    public struct EnvironmentVariable: Codable, Sendable, Hashable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }

        fileprivate var isValid: Bool {
            BuildRecipe.isSingleLine(name, limit: 128)
                && name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
                && BuildRecipe.isSingleLine(value, limit: 4_096, allowEmpty: true)
        }
    }

    public let baseImage: String
    public let script: String
    public let environment: [EnvironmentVariable]

    public init(
        script: String,
        baseImage: String = Self.ubuntuImage,
        environment: [EnvironmentVariable] = []
    ) {
        self.baseImage = baseImage
        self.script = script
        self.environment = environment
    }

    public static func isValidScript(_ script: String) -> Bool {
        script.utf8.count <= maximumScriptBytes && !script.contains("\0")
            && !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isValid: Bool {
        baseImage == Self.ubuntuImage
            && Self.isValidScript(script)
            && environment.count <= 32
            && Set(environment.map(\.name)).count == environment.count
            && environment.allSatisfy(\.isValid)
    }
}

public struct RecipeResources: Sendable, Hashable {
    public let cpu: ResourceLimit
    public let memory: MemoryLimit

    public init(cpu: ResourceLimit, memory: MemoryLimit) {
        self.cpu = cpu
        self.memory = memory
    }

    public static func standard(memoryGB: Int = 2) -> Self {
        Self(
            cpu: ResourceLimit(default: 2, min: 1, max: 8),
            memory: MemoryLimit(unit: .gb, default: memoryGB, min: 2, max: 16)
        )
    }

    public struct ResourceLimit: Sendable, Hashable {
        public let defaultValue: Int
        public let min: Int
        public let max: Int

        public init(default: Int, min: Int, max: Int) {
            self.defaultValue = `default`
            self.min = min
            self.max = max
        }
    }

    public struct MemoryLimit: Sendable, Hashable {
        public enum Unit: Sendable {
            case gb
            case mb
        }

        public let unit: Unit
        public let defaultValue: Int
        public let min: Int
        public let max: Int

        public init(unit: Unit, default defaultValue: Int, min: Int, max: Int) {
            self.unit = unit
            self.defaultValue = defaultValue
            self.min = min
            self.max = max
        }

        public var defaultMemory: MemoryQuantity? { quantity(defaultValue) }
        public var minimumMemory: MemoryQuantity? { quantity(min) }
        public var maximumMemory: MemoryQuantity? { quantity(max) }

        private func quantity(_ value: Int) -> MemoryQuantity? {
            switch unit {
            case .gb: MemoryQuantity(gigabytes: value)
            case .mb: MemoryQuantity(megabytes: value)
            }
        }
    }
}
