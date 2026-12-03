import AgentBottleContracts
import AgentBottleCore
import AgentBottleRuntime
import AgentBottleStorage
import AppKit
import Foundation
import OSLog
import agentbottleKit

@MainActor
final class AppCoordinator {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "App")

    let containerService: ContainerService
    let recipeCatalog = RecipeCatalog()
    let recipeIconStore = RecipeIconStore()
    let terminalLauncher: MacTerminalLauncher
    let appSettings: AppSettings
    let prerequisiteChecker: SystemPrerequisiteChecker
    let systemHealthMonitor: SystemHealthMonitor
    let terminationController: AppTerminationController
    let storageRecovery: WorkspaceStorageRecoveryController
    let desktopEffects: DesktopEffects

    private(set) var lifecycleService: WorkspaceLifecycleService?
    private(set) var actionRouter: WorkspaceActionRouter?
    private var storageResetCandidate: WorkspaceDatabaseResetCandidate?

    private var windowController: MainWindowController?
    private let appObservation = ObservationController()
    private let serviceObservation = ObservationController()

    private var isOpeningRepository = false
    private var hasTriggeredInitialWorkspaceLoad = false
    private var lastCompletedCheckID: UUID?
    private var lastSynchronizedRecoveries: [WorkspaceLifecycleRecovery] = []

    private var repositoryTask: Task<Void, Never>?
    private var catalogLoadTask: Task<Void, Never>?
    private var healthMonitorTask: Task<Void, Never>?
    private var workspaceLoadTask: Task<Void, Never>?
    private var systemActionTask: Task<Void, Never>?
    private var gracefulQuitTask: Task<Void, Never>?
    private var actionWorkerTasks: [UUID: Task<Void, Never>] = [:]

    init(desktopEffects: DesktopEffects = .live) {
        let container = ContainerService()
        let helperPath = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/agentbottle").path
        let launcher = MacTerminalLauncher(runtime: container, helperPath: helperPath)
        let settings = AppSettings()
        let checker = SystemServiceChecker(containerService: container)
        let prerequisite = SystemPrerequisiteChecker(
            runtimeResolver: ContainerRuntimeResolver(),
            systemChecker: checker,
            releaseChecker: ContainerRuntimeReleaseChecker()
        )
        let monitor = SystemHealthMonitor(checker: prerequisite)
        let termination = AppTerminationController()
        let recovery = WorkspaceStorageRecoveryController()

        self.containerService = container
        self.terminalLauncher = launcher
        self.appSettings = settings
        self.prerequisiteChecker = prerequisite
        self.systemHealthMonitor = monitor
        self.terminationController = termination
        self.storageRecovery = recovery
        self.desktopEffects = desktopEffects
    }

    func start() {
        NSApplication.shared.appearance = appSettings.appearance.nsAppearance
        catalogLoadTask = Task { [recipeCatalog] in await recipeCatalog.load() }

        let controller = MainWindowController(coordinator: self)
        self.windowController = controller
        controller.startObserving()
        controller.showWindow(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)

        appObservation.observe { [weak self] in
            self?.handleObservedAppState()
        }

        beginRepositoryOpen()
    }

    func stop() {
        appObservation.stop()
        serviceObservation.stop()
        windowController?.stopObserving()

        repositoryTask?.cancel()
        repositoryTask = nil

        catalogLoadTask?.cancel()
        catalogLoadTask = nil

        healthMonitorTask?.cancel()
        healthMonitorTask = nil

        workspaceLoadTask?.cancel()
        workspaceLoadTask = nil

        systemActionTask?.cancel()
        systemActionTask = nil

        gracefulQuitTask?.cancel()
        gracefulQuitTask = nil

        for task in actionWorkerTasks.values {
            task.cancel()
        }
        actionWorkerTasks.removeAll()
    }

    func showMainWindow() {
        windowController?.showWindow(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func showSettings() {
        showMainWindow()
        windowController?.navigate(to: .settings)
    }

    func retryOpeningRepository() {
        guard !isOpeningRepository, !terminationController.isWorkspaceDataResetInProgress else { return }
        storageResetCandidate = nil
        storageRecovery.clear()
        beginRepositoryOpen()
    }

    func requestStorageReset() {
        guard storageRecovery.canResetWorkspaceData,
              let candidate = storageResetCandidate,
              let window = windowController?.window else {
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Reset Workspace List?"
        alert.informativeText = "agentBottle will back up its database and start with an empty Workspace list. Existing containers, their files, and your project folders stay in place. Any running containers will keep running."
        alert.addButton(withTitle: "Cancel")
        let resetButton = alert.addButton(withTitle: "Back Up and Reset")
        resetButton.hasDestructiveAction = true

        AppAlertPresentation.beginSheet(alert, for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.startConfirmedStorageReset(matching: candidate)
        }
    }

    func refreshWorkspaces() {
        guard let lifecycleService else { return }
        workspaceLoadTask?.cancel()
        workspaceLoadTask = Task { [weak self, weak lifecycleService] in
            guard let lifecycleService else { return }
            await lifecycleService.refreshWorkspaces()
            guard !Task.isCancelled else { return }
            self?.workspaceLoadTask = nil
        }
    }

    func runSystemCheck() {
        systemActionTask?.cancel()
        systemActionTask = Task { [weak self] in
            guard let self else { return }
            await prerequisiteChecker.checkAll()
            systemActionTask = nil
        }
    }

    func runRecommendedKernelCheck() {
        systemActionTask?.cancel()
        systemActionTask = Task { [weak self] in
            guard let self else { return }
            if let result = await prerequisiteChecker.checkRecommendedKernel() {
                presentKernelCheckAlert(for: result)
            }
            systemActionTask = nil
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        logger.info("[app] app: user clicked Quit")

        if terminationController.isWorkspaceDataResetInProgress {
            terminationController.presentResetInProgressQuitAlert()
            return .terminateCancel
        }

        guard let lifecycleService, let actionRouter else {
            return unavailableLifecycleTerminationReply()
        }

        guard terminationController.beginGracefulQuit(),
              let requestID = terminationController.gracefulQuitRequestID else {
            return .terminateCancel
        }

        logger.info("[app] app: checking live Workspace state before quit")
        windowController?.setWorkspaceDetailsSuspended(true)
        gracefulQuitTask = Task { [weak self, weak lifecycleService, weak actionRouter] in
            guard let self, let lifecycleService, let actionRouter else { return }
            let shouldTerminate = await GracefulQuitWorkflow().run(
                actions: actionRouter,
                shutdown: lifecycleService,
                prompt: terminationController.presentQuitDecision(for:)
            )
            terminationController.complete(requestID: requestID, shouldTerminate: shouldTerminate)
            if !shouldTerminate { windowController?.setWorkspaceDetailsSuspended(false) }
            gracefulQuitTask = nil
        }
        return .terminateLater
    }

    // MARK: - Private

    private func handleObservedAppState() {
        NSApplication.shared.appearance = appSettings.appearance.nsAppearance

        let completedID = prerequisiteChecker.state.completedCheckID
        if completedID != lastCompletedCheckID {
            lastCompletedCheckID = completedID
            if completedID != nil && prerequisiteChecker.state.controlPlaneReady && hasTriggeredInitialWorkspaceLoad {
                refreshWorkspaces()
            }
            if completedID != nil && prerequisiteChecker.state.allMet {
                actionRouter?.resumeRecoveryIfSuspended()
            }
        }
    }

    private func handleObservedServices() {
        guard let lifecycleService, let actionRouter else { return }

        let recoveries = lifecycleService.recoveries
        if recoveries != lastSynchronizedRecoveries {
            lastSynchronizedRecoveries = recoveries
            actionRouter.synchronizeRecoveries(recoveries)
        }

        let activeIDs = Set(actionRouter.activeRequests.map(\.id))
        for request in actionRouter.activeRequests where actionWorkerTasks[request.id] == nil {
            actionWorkerTasks[request.id] = Task { [weak self, weak actionRouter, weak lifecycleService] in
                guard let actionRouter, let lifecycleService else { return }
                await actionRouter.perform(request, executor: lifecycleService)
                self?.actionWorkerTasks.removeValue(forKey: request.id)
            }
        }
        for taskID in actionWorkerTasks.keys where !activeIDs.contains(taskID) {
            actionWorkerTasks[taskID]?.cancel()
            actionWorkerTasks.removeValue(forKey: taskID)
        }
    }

    private func beginRepositoryOpen() {
        guard lifecycleService == nil, storageRecovery.error == nil, !isOpeningRepository else { return }
        isOpeningRepository = true
        repositoryTask = Task { [weak self] in
            await self?.openRepository()
        }
    }

    private func startConfirmedStorageReset(matching candidate: WorkspaceDatabaseResetCandidate) {
        guard lifecycleService == nil, !isOpeningRepository, storageRecovery.canResetWorkspaceData,
              storageResetCandidate == candidate,
              let requestID = terminationController.beginWorkspaceDataReset() else { return }
        repositoryTask = Task { [weak self] in
            await self?.resetWorkspaceDataAfterConfirmation(requestID: requestID, matching: candidate)
        }
    }

    private func openRepository() async {
        defer { isOpeningRepository = false }

        logger.info("[app] app: opening Workspace database")

        do {
            let leaseService = AdvisoryLockService(
                lockDirectory: try WorkspaceRepository.storageDirectory().appendingPathComponent("locks")
            )
            let repository = try await WorkspaceRepository.open(using: leaseService)
            guard !Task.isCancelled else {
                await closeCancelledRepository(repository)
                return
            }
            install(repository: repository, leaseService: leaseService)
            logger.info("[app] app: opened Workspace database")
            await checkSystemPrerequisites()
        } catch is CancellationError {
            return
        } catch {
            logger.error("[app] app: opening Workspace database failed: \(error.localizedDescription)")
            await prepareStorageRecovery(after: error)
        }
    }

    private func prepareStorageRecovery(after error: Error) async {
        switch error as? WorkspaceRepositoryError {
        case .storageCorrupted, .storageIncompatible:
            do {
                let databaseURL = try WorkspaceRepository.storageURL()
                let locks = AdvisoryLockService(
                    lockDirectory: databaseURL.deletingLastPathComponent().appendingPathComponent("locks")
                )
                storageResetCandidate = try await WorkspaceRepository.resetCandidate(databaseURL: databaseURL, using: locks)
                if storageResetCandidate == nil {
                    storageRecovery.present(WorkspaceRepositoryError.storageUnreadable(
                        "Workspace data changed. Retry opening it before resetting."
                    ))
                } else {
                    storageRecovery.present(error)
                }
            } catch {
                storageRecovery.present(error)
            }
        default:
            storageRecovery.present(error)
        }
    }

    private func resetWorkspaceDataAfterConfirmation(
        requestID: UUID,
        matching candidate: WorkspaceDatabaseResetCandidate
    ) async {
        defer { terminationController.completeWorkspaceDataReset(requestID: requestID) }

        logger.warning("[app] app: resetting Workspace data after user confirmation")
        do {
            let leaseService = AdvisoryLockService(
                lockDirectory: try WorkspaceRepository.storageDirectory().appendingPathComponent("locks")
            )
            let repository = try await WorkspaceRepository.resetAfterUserConfirmation(
                lockService: leaseService,
                matching: candidate
            )
            guard !Task.isCancelled else {
                await closeCancelledRepository(repository)
                return
            }
            storageResetCandidate = nil
            storageRecovery.clear()
            install(repository: repository, leaseService: leaseService)
            logger.info("[app] app: reset Workspace data after user confirmation")
            await checkSystemPrerequisites()
        } catch is CancellationError {
            return
        } catch {
            logger.error("[app] app: resetting Workspace data failed: \(error.localizedDescription)")
            storageRecovery.present(error)
        }
    }

    private func install(repository: WorkspaceRepository, leaseService: AdvisoryLockService) {
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: leaseService
        )
        let lifecycle = WorkspaceLifecycleService(
            coordinator: coordinator,
            recipeCatalog: recipeCatalog,
            terminalLauncher: terminalLauncher,
            appSettings: appSettings,
            prerequisiteState: prerequisiteChecker.state,
            systemChecker: prerequisiteChecker
        )
        lifecycleService = lifecycle
        actionRouter = WorkspaceActionRouter()
        lastSynchronizedRecoveries = []
        serviceObservation.stop()
        serviceObservation.observe { [weak self] in
            self?.handleObservedServices()
        }
        windowController?.handleServicesInstalled()

        if !hasTriggeredInitialWorkspaceLoad {
            hasTriggeredInitialWorkspaceLoad = true
            workspaceLoadTask = Task { [weak self, weak lifecycle] in
                guard let lifecycle else { return }
                await lifecycle.loadWorkspaces()
                guard !Task.isCancelled else { return }
                self?.workspaceLoadTask = nil
            }
        }

        startSystemHealthMonitoring()
    }

    private func closeCancelledRepository(_ repository: WorkspaceRepository) async {
        do {
            try await repository.close()
        } catch {
            logger.error("[io] app: closing cancelled Workspace repository failed: \(error.localizedDescription)")
        }
    }

    private func startSystemHealthMonitoring() {
        guard healthMonitorTask == nil else { return }
        healthMonitorTask = Task { [weak self] in
            guard let self else { return }
            await systemHealthMonitor.run()
            healthMonitorTask = nil
        }
    }

    private func checkSystemPrerequisites() async {
        await prerequisiteChecker.checkAll()
        if !prerequisiteChecker.state.allMet {
            windowController?.navigate(to: .system)
        }
    }

    private func runKernelUpdate() {
        systemActionTask?.cancel()
        systemActionTask = Task { [weak self] in
            guard let self else { return }
            let didUpdate = await prerequisiteChecker.updateKernel()
            presentKernelUpdateAlert(didUpdate: didUpdate)
            systemActionTask = nil
        }
    }

    private func presentKernelCheckAlert(for result: RecommendedKernelProbe) {
        switch result {
        case .matches:
            desktopEffects.presentSheetAlert(
                "Kernel Is Current",
                "Matches the recommended runtime kernel.",
                "OK",
                nil,
                nil
            )
        case .different:
            desktopEffects.presentSheetAlert(
                "Kernel Update Available",
                "Applies to new Workspaces only.",
                "Update Kernel",
                "Not Now"
            ) { [weak self] in
                self?.runKernelUpdate()
            }
        case .unavailable:
            desktopEffects.presentSheetAlert(
                "Kernel Check Failed",
                "Verify the container service is running.",
                "OK",
                nil,
                nil
            )
        }
    }

    private func presentKernelUpdateAlert(didUpdate: Bool) {
        if didUpdate {
            desktopEffects.presentSheetAlert(
                "Kernel Updated",
                "Applies to new Workspaces only.",
                "OK",
                nil,
                nil
            )
        } else {
            desktopEffects.presentSheetAlert(
                "Kernel Update Failed",
                "Check the Runtime section and try again.",
                "OK",
                nil,
                nil
            )
        }
    }

    private func unavailableLifecycleTerminationReply() -> NSApplication.TerminateReply {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Workspace status is unavailable."
        alert.informativeText = "agentBottle cannot check whether Workspaces are running. Quit now and leave them unchanged, or cancel and resolve the issue first."
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        return AppAlertPresentation.runModal(alert) == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}
