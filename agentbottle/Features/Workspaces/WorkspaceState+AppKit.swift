import AgentBottleContracts
import AppKit

extension Workspace.WorkspaceState {
    var statusColor: NSColor {
        switch self {
        case .running:
            return .systemGreen
        case .creating, .starting, .stopping, .installing:
            return .systemOrange
        case .stopped:
            return .secondaryLabelColor
        case .error:
            return .systemRed
        }
    }
}
