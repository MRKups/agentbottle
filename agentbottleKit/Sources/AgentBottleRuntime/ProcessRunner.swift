import AgentBottleContracts
import Foundation
import OSLog
import Darwin

public struct ProcessRunner {

    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ProcessRunner")
    private static let captureLimit = 4 * 1_024 * 1_024
    private static let buildCaptureLimit = 128 * 1_024
    private static let progressLineLimit = 4 * 1_024
    private static let progressLineCountLimit = 512

    private struct InvocationState: Sendable {
        var processGroupID: pid_t?
        var continuation: CheckedContinuation<ProcessResult, any Error>?
        var exit: Exit?
        var finished = false
    }

    private struct Exit: Sendable {
        let code: Int32
        let reason: Process.TerminationReason
    }

    private enum Completion: Sendable {
        case exited
        case timedOut
        case cancelled
        case launchFailed(any Error)

        var interruptsProcess: Bool {
            switch self {
            case .timedOut, .cancelled: true
            case .exited, .launchFailed: false
            }
        }
    }

    public struct ProcessResult: Sendable {
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32
        public let terminationReason: Process.TerminationReason
        public let timedOut: Bool
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool

        public init(
            stdout: String,
            stderr: String,
            exitCode: Int32,
            terminationReason: Process.TerminationReason,
            timedOut: Bool? = nil,
            stdoutTruncated: Bool = false,
            stderrTruncated: Bool = false
        ) {
            self.stdout = stdout
            self.stderr = stderr
            self.exitCode = exitCode
            self.terminationReason = terminationReason
            self.timedOut = timedOut ?? (terminationReason == .uncaughtSignal && exitCode == SIGTERM)
            self.stdoutTruncated = stdoutTruncated
            self.stderrTruncated = stderrTruncated
        }
    }

    @discardableResult
    public static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = 120,
        label: String = "app",
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessResult {
        let deadline = DispatchTime.now() + timeout
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let argString = arguments.joined(separator: " ")
        logger.debug("[cli] \(label): spawning \(executableURL.path) \(argString)")

        let invocation = OSAllocatedUnfairLock(initialState: InvocationState())
        let limit = onProgress == nil ? captureLimit : buildCaptureLimit
        let stdoutStore = OSAllocatedUnfairLock(initialState: OutputCapture(limit: limit))
        let stderrStore = OSAllocatedUnfairLock(initialState: OutputCapture(limit: limit))
        let finish: @Sendable (Completion) -> Void = { completion in
            let snapshot = invocation.withLock { state -> InvocationState? in
                guard !state.finished else { return nil }
                let snapshot = state
                state.finished = true
                state.continuation = nil
                state.processGroupID = nil
                return snapshot
            }
            guard let snapshot, let continuation = snapshot.continuation else { return }
            if completion.interruptsProcess, let pid = snapshot.processGroupID {
                terminateProcessGroup(pid)
            }

            switch completion {
            case .cancelled:
                logger.debug("[cli] \(label): cancelled")
                continuation.resume(throwing: CancellationError())
            case .launchFailed(let error):
                continuation.resume(throwing: error)
            case .exited, .timedOut:
                let timedOut = completion.interruptsProcess
                let exit = snapshot.exit ?? Exit(code: SIGKILL, reason: .uncaughtSignal)
                if timedOut {
                    logger.warning("[cli] \(label): timed out after \(timeout)s")
                } else {
                    logger.debug("[cli] \(label): exited code \(exit.code)")
                }
                let stdout = stdoutStore.withLock { $0 }
                let stderr = stderrStore.withLock { $0 }
                continuation.resume(returning: ProcessResult(
                    stdout: stdout.text,
                    stderr: stderr.text,
                    exitCode: exit.code,
                    terminationReason: exit.reason,
                    timedOut: timedOut,
                    stdoutTruncated: stdout.truncated,
                    stderrTruncated: stderr.truncated || stderr.progressWasLimited
                ))
            }
        }

        let timeoutTimer = DispatchSource.makeTimerSource(queue: .global())
        timeoutTimer.schedule(deadline: deadline)
        timeoutTimer.setEventHandler { finish(.timedOut) }
        defer { timeoutTimer.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let installed = invocation.withLock { state in
                    guard !state.finished else { return false }
                    state.continuation = continuation
                    return true
                }
                timeoutTimer.activate()
                guard installed else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let isFinished: @Sendable () -> Bool = { invocation.withLock { $0.finished } }
                DispatchQueue.global().async {
                    guard !isFinished() else { return }
                    let group = DispatchGroup()
                    let progressQueue = DispatchQueue(label: "com.agentbottle.process-progress")
                    group.enter()
                    process.terminationHandler = { child in
                        invocation.withLock {
                            $0.exit = Exit(code: child.terminationStatus, reason: child.terminationReason)
                        }
                        group.leave()
                    }
                    do {
                        try process.run()
                        let isCurrent = invocation.withLock { state in
                            guard !state.finished else { return false }
                            state.processGroupID = process.processIdentifier
                            return true
                        }
                        guard isCurrent else {
                            terminateProcessGroup(process.processIdentifier)
                            return
                        }

                        group.enter()
                        DispatchQueue.global().async {
                            drain(stdoutPipe.fileHandleForReading, output: stdoutStore, isFinished: isFinished)
                            group.leave()
                        }

                        group.enter()
                        DispatchQueue.global().async {
                            let deliver: (@Sendable (String) -> Void)?
                            if let onProgress {
                                deliver = { line in
                                    progressQueue.async {
                                        if !isFinished() { onProgress(line) }
                                    }
                                }
                            } else {
                                deliver = nil
                            }
                            drain(stderrPipe.fileHandleForReading, output: stderrStore, isFinished: isFinished, onProgress: deliver)
                            group.leave()
                        }

                        group.notify(queue: progressQueue) {
                            finish(.exited)
                        }
                    } catch {
                        finish(.launchFailed(error))
                    }
                }
            }
        } onCancel: {
            finish(.cancelled)
        }
    }

    private struct OutputCapture {
        let limit: Int
        private var bytes = Data()
        private var nextOffset = 0
        private(set) var truncated = false
        var progressWasLimited = false

        init(limit: Int) {
            self.limit = limit
        }

        mutating func append(_ chunk: Data) {
            let free = limit - bytes.count
            bytes.append(contentsOf: chunk.prefix(free))
            let overflow = chunk.dropFirst(free)
            guard !overflow.isEmpty else { return }
            truncated = true

            // Keep the tail for the final error without copying the whole buffer on each read.
            if overflow.count >= limit {
                bytes = Data(overflow.suffix(limit))
                nextOffset = 0
                return
            }
            let firstCount = min(overflow.count, limit - nextOffset)
            bytes.replaceSubrange(nextOffset ..< nextOffset + firstCount, with: overflow.prefix(firstCount))
            let wrapped = overflow.dropFirst(firstCount)
            bytes.replaceSubrange(0 ..< wrapped.count, with: wrapped)
            nextOffset = (nextOffset + overflow.count) % limit
        }

        var text: String {
            if !truncated { return String(decoding: bytes, as: UTF8.self) }
            var tail = Data(bytes.suffix(from: nextOffset))
            tail.append(contentsOf: bytes.prefix(nextOffset))
            return "[Earlier output omitted]\n" + String(decoding: tail, as: UTF8.self)
        }
    }

    private static func drain(
        _ file: FileHandle,
        output: OSAllocatedUnfairLock<OutputCapture>,
        isFinished: @Sendable () -> Bool,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) {
        let descriptor = file.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { return }
        var pendingLine = Data()
        var lineWasLimited = false
        var lineCount = 0
        var progressWasLimited = false
        var buffer = [UInt8](repeating: 0, count: 16_384)

        while !isFinished() {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                guard errno == EAGAIN || errno == EWOULDBLOCK else { break }
                var item = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&item, 1, 50)
                continue
            }
            let chunk = Data(buffer.prefix(count))
            output.withLock { $0.append(chunk) }
            guard let onProgress else { continue }
            var index = chunk.startIndex
            while index < chunk.endIndex, lineCount < progressLineCountLimit {
                let end = chunk[index...].firstIndex(of: 0x0A) ?? chunk.endIndex
                let segment = chunk[index ..< end]
                let available = progressLineLimit - pendingLine.count
                if segment.count > available { lineWasLimited = true }
                pendingLine.append(contentsOf: segment.prefix(available))
                guard end < chunk.endIndex else { break }
                emitProgressLine(pendingLine, truncated: lineWasLimited, to: onProgress)
                progressWasLimited = progressWasLimited || lineWasLimited
                pendingLine.removeAll(keepingCapacity: true)
                lineWasLimited = false
                lineCount += 1
                index = end + 1
            }
            if index < chunk.endIndex && lineCount == progressLineCountLimit {
                progressWasLimited = true
            }
        }

        if let onProgress {
            if !pendingLine.isEmpty { emitProgressLine(pendingLine, truncated: lineWasLimited, to: onProgress) }
            if progressWasLimited { onProgress("[Some live build output was omitted]") }
        }
        let wasLimited = progressWasLimited || lineWasLimited
        output.withLock { $0.progressWasLimited = wasLimited }
    }

    private static func emitProgressLine(
        _ data: Data,
        truncated: Bool,
        to onProgress: @Sendable (String) -> Void
    ) {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { onProgress(text + (truncated ? " [line shortened]" : "")) }
    }

    private static func terminateProcessGroup(_ processGroupID: pid_t) {
        guard processGroupID > 0 else { return }

        // Foundation gives each child a process group. Let the CLI forward TERM
        // to the guest before killing commands that do not exit on their own.
        if Darwin.kill(-processGroupID, SIGTERM) == 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) {
                _ = Darwin.kill(-processGroupID, SIGKILL)
            }
        }
    }
}
