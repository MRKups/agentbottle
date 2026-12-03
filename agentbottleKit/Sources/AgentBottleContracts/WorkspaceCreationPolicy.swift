import Foundation

public struct WorkspaceResourceAllocation: Codable, Hashable, Sendable {
    public let cpus: Int
    public let memory: MemoryQuantity

    public init(cpus: Int, memory: MemoryQuantity) {
        self.cpus = cpus
        self.memory = memory
    }
}

public struct WorkspaceHostCapacity: Codable, Hashable, Sendable {
    public let cpus: Int
    public let memory: MemoryQuantity

    public init(cpus: Int, memory: MemoryQuantity) {
        self.cpus = cpus
        self.memory = memory
    }
}

public struct WorkspaceCreationRequest: Sendable {
    public let id: UUID
    public let name: String
    public let projectPath: URL
    public let cpus: Int?
    public let memory: MemoryQuantity?

    public init(
        id: UUID = UUID(),
        name: String,
        projectPath: URL,
        cpus: Int? = nil,
        memory: MemoryQuantity? = nil
    ) {
        self.id = id
        self.name = name
        self.projectPath = projectPath
        self.cpus = cpus
        self.memory = memory
    }
}

public struct WorkspaceCreationPlan: Sendable {
    public let id: UUID
    public let name: String
    public let projectPath: URL
    public let resources: WorkspaceResourceAllocation
    public let template: CapturedWorkspaceTemplate

    public func makeInitialWorkspace(terminalOverride: String? = nil) -> Workspace {
        Workspace(
            id: id,
            name: name,
            state: .creating,
            recipeID: template.recipeID,
            terminalOverride: terminalOverride,
            projectPath: projectPath,
            mountPoint: template.workspaceMountPoint,
            cpus: resources.cpus,
            memoryMB: resources.memory.megabytes,
            imageTag: template.imageReference,
            baseImage: template.build.baseImage
        )
    }
}

public enum WorkspaceShell {
    public static let loginArguments = ["/bin/bash", "-il"]
    public static let sessionArguments = ["sh", "-c", "/bin/bash -il; exit 0"]
}

public struct WorkspaceFolderIdentity: Codable, Hashable, Sendable {
    public let volume: String
    public let inode: UInt64
    public let birthSeconds: Int
    public let birthNanoseconds: Int

    public init(volume: String, inode: UInt64, birthSeconds: Int, birthNanoseconds: Int) {
        self.volume = volume
        self.inode = inode
        self.birthSeconds = birthSeconds
        self.birthNanoseconds = birthNanoseconds
    }
}

/// The build and launch settings saved with one Workspace, independent of the Catalog.
public struct CapturedWorkspaceTemplate: Codable, Hashable, Sendable {
    public let recipeID: String
    public let imageReference: String
    public let build: RecipeBuild
    public let launch: [String]
    public let detectionCommand: String?
    public let versionCommand: [String]?
    public let workspaceMountPoint: String
    public let resources: WorkspaceResourceAllocation

    public init(
        recipeID: String,
        imageReference: String,
        build: RecipeBuild,
        launch: [String],
        detectionCommand: String? = nil,
        versionCommand: [String]?,
        workspaceMountPoint: String,
        resources: WorkspaceResourceAllocation
    ) {
        self.recipeID = recipeID
        self.imageReference = imageReference
        self.build = build
        self.launch = launch
        self.detectionCommand = detectionCommand
        self.versionCommand = versionCommand
        self.workspaceMountPoint = workspaceMountPoint
        self.resources = resources
    }

    public var toolCheck: RecipeToolCheck? {
        launch.first.map { RecipeToolCheck(executable: $0, detectionCommand: detectionCommand) }
    }

    public static func generatedImageReference(toolID: String, workspaceID: UUID) -> String {
        "agentbottle/\(toolID):\(workspaceID.uuidString.lowercased())"
    }

    public func generatedImageReference(for workspaceID: UUID) -> String? {
        guard BuildRecipe.isValidID(recipeID) else { return nil }
        let expected = Self.generatedImageReference(toolID: recipeID, workspaceID: workspaceID)
        return imageReference == expected ? expected : nil
    }

    public func isValid(for workspace: Workspace) -> Bool {
        workspace.hasValidInvariants
            && workspace.recipeID == recipeID
            && workspace.mountPoint == workspaceMountPoint
            && workspace.cpus == resources.cpus
            && workspace.memoryMB == resources.memory.megabytes
            && workspace.imageTag == imageReference
            && workspace.baseImage == build.baseImage
            && isValidForBuild
            && generatedImageReference(for: workspace.id) != nil
    }

    public var isValidForBuild: Bool {
        BuildRecipe.isValidID(recipeID)
            && build.isValid
            && Self.isValidMountPoint(workspaceMountPoint)
            && (launch.first.map(BuildRecipe.isLaunchExecutable) ?? false)
            && BuildRecipe.areValidArguments(launch)
            && (detectionCommand.map(BuildRecipe.isValidDetectionCommand) ?? true)
            && (versionCommand.map(BuildRecipe.areValidArguments) ?? true)
            && isGeneratedImageReference
    }

    private var isGeneratedImageReference: Bool {
        guard let tag = imageReference.split(separator: ":").last,
              let id = UUID(uuidString: String(tag)) else { return false }
        return generatedImageReference(for: id) != nil
    }

    private static func isValidMountPoint(_ path: String) -> Bool {
        guard BuildRecipe.isSingleLine(path, limit: 1_024),
              path.hasPrefix("/"), !path.contains(":") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

public enum WorkspaceCreationPolicyError: Error, LocalizedError, Equatable, Sendable {
    case invalidWorkspaceName
    case invalidProjectPath
    case invalidHostCapacity
    case invalidRecipe
    case invalidRecipeResources
    case insufficientCPUCapacity(required: Int, available: Int)
    case insufficientMemoryCapacity(requiredMB: Int, availableMB: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidWorkspaceName: "The Workspace name is empty or too long."
        case .invalidProjectPath: "The project folder is invalid."
        case .invalidHostCapacity: "This Mac did not report usable CPU capacity."
        case .invalidRecipe: "This build recipe could not be read."
        case .invalidRecipeResources: "This recipe has invalid resource limits."
        case .insufficientCPUCapacity(let required, let available):
            "This recipe needs \(required) CPU cores. This Mac has \(available) available."
        case .insufficientMemoryCapacity(let required, let available):
            "This recipe needs \(required) MB of memory. This Mac has \(available) MB available."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .invalidWorkspaceName: "Enter a Workspace name of at most 64 bytes."
        case .invalidProjectPath: "Choose a project folder on this Mac."
        default: "Choose another recipe in the Catalog."
        }
    }
}

public struct WorkspaceCreationPolicy: Sendable {
    public init() {}

    public func resolve(
        recipe: BuildRecipe,
        hostCapacity: WorkspaceHostCapacity,
        request: WorkspaceCreationRequest
    ) throws(WorkspaceCreationPolicyError) -> WorkspaceCreationPlan {
        guard let name = Workspace.normalizedWorkspaceName(request.name) else {
            throw .invalidWorkspaceName
        }
        guard request.projectPath.isFileURL, !request.projectPath.path.isEmpty else {
            throw .invalidProjectPath
        }
        guard hostCapacity.cpus > 0 else { throw .invalidHostCapacity }
        guard recipe.isValid else { throw .invalidRecipe }

        let cpu = try resolveCPUs(limits: recipe.resources.cpu, hostCPUs: hostCapacity.cpus, selected: request.cpus)
        let memory = try resolveMemory(
            limits: recipe.resources.memory, hostMemory: hostCapacity.memory, selected: request.memory
        )
        let resources = WorkspaceResourceAllocation(cpus: cpu, memory: memory)
        let template = CapturedWorkspaceTemplate(
            recipeID: recipe.id,
            imageReference: CapturedWorkspaceTemplate.generatedImageReference(toolID: recipe.id, workspaceID: request.id),
            build: recipe.build,
            launch: recipe.launch,
            detectionCommand: recipe.detectionCommand,
            versionCommand: recipe.versionCommand,
            workspaceMountPoint: BuildRecipe.projectMountPoint,
            resources: resources
        )
        return WorkspaceCreationPlan(
            id: request.id, name: name, projectPath: request.projectPath, resources: resources, template: template
        )
    }

    private func resolveCPUs(
        limits: RecipeResources.ResourceLimit,
        hostCPUs: Int,
        selected: Int?
    ) throws(WorkspaceCreationPolicyError) -> Int {
        guard limits.min > 0, limits.defaultValue >= limits.min, limits.defaultValue <= limits.max else {
            throw .invalidRecipeResources
        }
        let maximum = min(limits.max, hostCPUs, Workspace.maxSupportedCPUs)
        guard maximum >= limits.min else {
            throw .insufficientCPUCapacity(required: limits.min, available: maximum)
        }
        return min(max(selected ?? limits.defaultValue, limits.min), maximum)
    }

    private func resolveMemory(
        limits: RecipeResources.MemoryLimit,
        hostMemory: MemoryQuantity,
        selected: MemoryQuantity?
    ) throws(WorkspaceCreationPolicyError) -> MemoryQuantity {
        guard let minimum = limits.minimumMemory,
              let defaultValue = limits.defaultMemory,
              let recipeMaximum = limits.maximumMemory,
              minimum <= defaultValue, defaultValue <= recipeMaximum else {
            throw .invalidRecipeResources
        }
        let supportedMemory = MemoryQuantity(megabytes: Workspace.maxSupportedMemoryMB) ?? hostMemory
        let maximum = min(recipeMaximum, hostMemory, supportedMemory)
        guard maximum >= minimum else {
            throw .insufficientMemoryCapacity(requiredMB: minimum.megabytes, availableMB: maximum.megabytes)
        }
        return min(max(selected ?? defaultValue, minimum), maximum)
    }
}
