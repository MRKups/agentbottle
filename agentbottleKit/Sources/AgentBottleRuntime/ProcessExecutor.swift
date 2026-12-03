import AgentBottleContracts
import Foundation

public struct ProcessExecutor: Sendable {
    public typealias Run = @Sendable (
        _ executableURL: URL,
        _ arguments: [String],
        _ timeout: TimeInterval,
        _ label: String,
        _ onProgress: (@Sendable (String) -> Void)?
    ) async throws -> ProcessRunner.ProcessResult

    private let runOperation: Run

    public init(run: @escaping Run) {
        runOperation = run
    }

    public func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = 120,
        label: String = "app",
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessRunner.ProcessResult {
        try await runOperation(executableURL, arguments, timeout, label, onProgress)
    }

    public static let live = ProcessExecutor { executableURL, arguments, timeout, label, onProgress in
        try await ProcessRunner.runProcess(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout,
            label: label,
            onProgress: onProgress
        )
    }
}
