import AgentBottleContracts
import Foundation
import OSLog

/// Probing and backoff waits against booting containers and installed agent tools.
public struct ContainerReadinessProbes: Sendable {
    public static let readinessProbeTimeout: TimeInterval = 3

    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ContainerReadinessProbes")
    private let retryDelay: RetryDelay

    public init(retryDelay: RetryDelay = .live) {
        self.retryDelay = retryDelay
    }

    public func waitForReady(
        name: String,
        maxRetries: Int = 15,
        isRunning: @Sendable () async throws -> Bool,
        execCommand: @Sendable (_ command: [String], _ timeout: TimeInterval) async throws -> String,
        onProgress: (@Sendable (ReadinessPhase) async -> Void)? = nil
    ) async throws -> [String] {
        logger.info("[guest] \(name): probing readiness")
        guard maxRetries > 0 else {
            throw Workspace.WorkspaceError.readinessTimedOut(
                reason: "VM did not become ready within 0 seconds"
            )
        }
        let delays = Self.backoffDelays(count: maxRetries)
        var bootLog: [String] = []

        for attempt in 1...delays.count {
            try Task.checkCancellation()

            let running = try await isRunning()
            if running {
                do {
                    let output = try await execCommand(["echo", "ready"], Self.readinessProbeTimeout)
                    if output == "ready" {
                        logger.info("[guest] \(name): ready (attempt \(attempt))")
                        let totalElapsed = delays.prefix(attempt - 1).reduce(0, +)
                        if let onProgress {
                            await onProgress(ReadinessPhase(
                                attempt: attempt,
                                maxAttempts: maxRetries,
                                elapsed: totalElapsed,
                                stage: .ready,
                                message: "The Workspace responded to its readiness check."
                            ))
                        }
                        return bootLog
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let msg = error.localizedDescription
                    bootLog.append("[attempt \(attempt)] \(msg)")
                    logger.debug("[guest] \(name): probing readiness (attempt \(attempt)/\(delays.count)): \(msg)")
                }
            } else {
                bootLog.append("[attempt \(attempt)] VM not running yet")
                logger.debug("[guest] \(name): lifecycle not running yet (attempt \(attempt)/\(delays.count))")
            }

            let totalElapsed = delays.prefix(attempt).reduce(0, +)
            let stage: ReadinessPhase.Stage = running ? .waitingForAgent : .waitingForBoot
            let message = bootLog.last ?? "[attempt \(attempt)] Waiting for the Workspace."
            if let onProgress {
                await onProgress(ReadinessPhase(
                    attempt: attempt,
                    maxAttempts: maxRetries,
                    elapsed: totalElapsed,
                    stage: stage,
                    message: message
                ))
            }

            if attempt < delays.count {
                try await retryDelay.sleep(for: delays[attempt - 1])
            }
        }

        let budget = Int(delays.dropLast().reduce(0, +).rounded())
        throw Workspace.WorkspaceError.readinessTimedOut(
            reason: "VM did not become ready within \(budget) seconds"
        )
    }

    public func waitForTool(
        name: String,
        check: RecipeToolCheck,
        isRunning: @Sendable () async throws -> Bool,
        execCommand: @Sendable (_ command: [String], _ timeout: TimeInterval) async throws -> String
    ) async throws {
        let executable = check.executable
        logger.info("[guest] \(name): probing tool readiness (\(executable))")
        let delays: [TimeInterval] = [0.5, 1, 2, 4, 4, 4, 4, 4]
        let command = check.readinessArguments

        for attempt in 1...delays.count {
            try Task.checkCancellation()

            guard try await isRunning() else {
                logger.error("[guest] \(name): workspace not running during tool readiness probe")
                throw Workspace.WorkspaceError.containerStartFailed(
                    reason: "Workspace stopped during tool readiness probe"
                )
            }

            do {
                _ = try await execCommand(command, Self.readinessProbeTimeout)
                logger.info("[guest] \(name): tool ready (\(executable), attempt \(attempt))")
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.debug("[guest] \(name): tool not ready (\(executable), attempt \(attempt)/\(delays.count))")
            }

            if attempt < delays.count {
                try await retryDelay.sleep(for: delays[attempt - 1])
            }
        }

        let budget = Int(delays.dropLast().reduce(0, +).rounded())
        logger.error("[guest] \(name): tool not ready after ~\(budget)s (\(executable))")
        throw Workspace.WorkspaceError.toolNotReady(tool: executable)
    }

    public func waitForSessionMarker(
        name: String,
        sessionID: String,
        execCommand: @Sendable (_ command: [String], _ timeout: TimeInterval) async throws -> String
    ) async throws -> Bool {
        let markerPath = "/tmp/\(AppConstants.sessionMarkerPrefix)\(sessionID)"
        let delays: [TimeInterval] = [0.5, 1]

        logger.info("[guest] \(name): confirming terminal session marker")
        for attempt in 0...delays.count {
            try Task.checkCancellation()
            let output = try await execCommand(
                [
                    "sh", "-c",
                    "if test -d \"$1\"; then echo YES; else echo NO; fi; exit 0",
                    "_", markerPath,
                ],
                2
            )

            switch output {
            case "YES":
                logger.info("[guest] \(name): terminal session marker confirmed")
                return true
            case "NO":
                break
            default:
                throw Workspace.WorkspaceError.containerCommandFailed(
                    command: "container exec \(name) session marker check",
                    reason: "Session marker check returned unexpected output: \(output)"
                )
            }

            if attempt < delays.count {
                try await retryDelay.sleep(for: delays[attempt])
            }
        }

        logger.info("[guest] \(name): terminal session marker was not confirmed")
        return false
    }

    /// Exponential backoff schedule for a positive attempt count: 0.5, 1, 2, 4, 4, ... seconds.
    private static func backoffDelays(count: Int) -> [Double] {
        var delays: [Double] = []
        var current = 0.5
        for _ in 0..<count {
            delays.append(current)
            current = Swift.min(current * 2, 4)
        }
        return delays
    }
}
