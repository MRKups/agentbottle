import Foundation
import AgentBottleContracts

enum WorkspaceAction {
    struct CreationInput {
        let workspaceID: Workspace.ID
        let name: String
        let recipeID: String
        let projectPath: URL
        let cpus: Int
        let memory: MemoryQuantity

        init(
            workspaceID: Workspace.ID = UUID(),
            name: String,
            recipeID: String,
            projectPath: URL,
            cpus: Int,
            memory: MemoryQuantity
        ) {
            self.workspaceID = workspaceID
            self.name = name
            self.recipeID = recipeID
            self.projectPath = projectPath
            self.cpus = cpus
            self.memory = memory
        }
    }

    case create(CreationInput)
    case launchAgent(Workspace.ID, terminal: TerminalType?)
    case launchShell(Workspace.ID, terminal: TerminalType?)
    case stop(Workspace.ID)
    case retryStart(Workspace.ID)
    case persistTerminal(Workspace.ID, terminal: TerminalType)
    case clearTerminal(Workspace.ID)
    case revealWorkspace(Workspace.ID)
    case copyConnectCommand(Workspace.ID)
    case delete(Workspace.ID)
    case retryReadiness(WorkspaceLifecycleRecovery)
    case recreate(WorkspaceLifecycleRecovery)
    case cancelReadinessRecovery(WorkspaceLifecycleRecovery)

    var operationWorkspaceID: Workspace.ID? {
        switch self {
        case .create(let input): input.workspaceID
        case .launchAgent(let id, _), .launchShell(let id, _), .stop(let id),
             .retryStart(let id), .delete(let id): id
        case .retryReadiness, .recreate, .cancelReadinessRecovery,
             .persistTerminal, .clearTerminal, .revealWorkspace, .copyConnectCommand: nil
        }
    }
}
