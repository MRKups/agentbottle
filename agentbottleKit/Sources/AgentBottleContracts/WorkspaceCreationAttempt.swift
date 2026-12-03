import Foundation

/// The durable recovery record for a Workspace whose first creation attempt has not completed.
public struct WorkspaceCreationAttempt: Hashable, Sendable {
    public let workspaceID: UUID
    public let token: UUID
    public let template: CapturedWorkspaceTemplate

    public init(
        workspaceID: UUID,
        token: UUID,
        template: CapturedWorkspaceTemplate
    ) {
        self.workspaceID = workspaceID
        self.token = token
        self.template = template
    }
}
