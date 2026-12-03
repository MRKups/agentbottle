import OSLog
import AgentBottleContracts

/// Schedules liveness observation while the app is running. It owns no UI or process logic.
@MainActor
final class SystemHealthMonitor {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "SystemHealthMonitor")
    private let checker: SystemPrerequisiteChecker
    private let delay: RetryDelay

    init(checker: SystemPrerequisiteChecker, delay: RetryDelay = .live) {
        self.checker = checker
        self.delay = delay
    }

    func run() async {
        logger.info("[app] app: monitoring container control-plane health")
        defer { logger.info("[app] app: stopped monitoring container control-plane health") }

        while !Task.isCancelled {
            do {
                try await delay.sleep(for: 60)
            } catch is CancellationError {
                return
            } catch {
                logger.error("[app] app: container health monitor delay failed: \(error.localizedDescription)")
                return
            }

            guard !Task.isCancelled else { return }
            await checker.pollLiveness()
        }
    }
}
