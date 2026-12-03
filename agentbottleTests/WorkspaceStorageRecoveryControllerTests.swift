import Testing
@testable import AgentBottleContracts

@Suite("Workspace storage recovery")
@MainActor
struct WorkspaceStorageRecoveryControllerTests {
    @Test("busy and unreadable storage offer retry without destructive reset")
    func retryOnlyStorageErrorsDoNotOfferReset() {
        let controller = WorkspaceStorageRecoveryController()

        controller.present(WorkspaceRepositoryError.storageBusy)
        #expect(!controller.canResetWorkspaceData)
        #expect(controller.title == "Workspace Data Is In Use")

        controller.present(WorkspaceRepositoryError.storageUnreadable("Permission denied"))
        #expect(!controller.canResetWorkspaceData)
        #expect(controller.title == "Workspace Data Cannot Be Opened")
    }

    @Test("corrupt and incompatible storage retain reset eligibility after reset failure")
    func destructiveRecoveryRetainsItsOriginalClassification() {
        let controller = WorkspaceStorageRecoveryController()

        controller.present(WorkspaceRepositoryError.storageIncompatible)
        #expect(controller.message.contains("Nothing has been changed"))

        controller.present(WorkspaceRepositoryError.databaseResetFailed("One Workspace was deleted. Two remain."))

        #expect(controller.canResetWorkspaceData)
        #expect(controller.title == "Workspace Data Needs Attention")
        #expect(controller.message.contains("One Workspace was deleted. Two remain."))
        #expect(!controller.message.contains("Nothing has been changed"))

        controller.clear()
        controller.present(WorkspaceRepositoryError.storageCorrupted("SQLite returned malformed data"))
        #expect(controller.canResetWorkspaceData)
        #expect(controller.title == "Workspace Data Is Damaged")
    }
}
