import Foundation

public enum WorkspaceRefreshPolicy {
    public static func reconcile(
        current: [Workspace],
        persisted: [Workspace],
        activeWorkspaceIDs: Set<Workspace.ID>
    ) -> [Workspace] {
        let persistedByID = Dictionary(uniqueKeysWithValues: persisted.map { ($0.id, $0) })
        let currentIDs = Set(current.map(\.id))

        var reconciled = current.compactMap { workspace in
            if activeWorkspaceIDs.contains(workspace.id) {
                return workspace
            }
            return persistedByID[workspace.id]
        }

        let additions = persisted
            .filter { !currentIDs.contains($0.id) && !activeWorkspaceIDs.contains($0.id) }
            .sorted {
                if $0.createdAt != $1.createdAt {
                    return $0.createdAt < $1.createdAt
                }
                return $0.id.uuidString < $1.id.uuidString
            }
        reconciled.append(contentsOf: additions)
        return reconciled
    }
}
