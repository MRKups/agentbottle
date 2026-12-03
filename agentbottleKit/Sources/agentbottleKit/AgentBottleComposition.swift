import AgentBottleContracts
import AgentBottleCore
import AgentBottleRecipes
import AgentBottleRuntime
import AgentBottleStorage
import Foundation

// Composition extensions wiring concrete Runtime, Recipes, and Storage adapters into Core orchestrators.
extension WorkspaceLifecycleCoordinator {
    public init(
        containerService: ContainerService,
        repository: WorkspaceRepository,
        leaseService: AdvisoryLockService
    ) {
        self.init(
            runtime: containerService,
            imageBuilder: containerService,
            store: repository,
            recipeProvisioner: RecipeProvisioner(imageBuilder: containerService),
            guestProbe: ContainerGuestProbeAdapter(runtime: containerService),
            locks: leaseService
        )
    }
}
