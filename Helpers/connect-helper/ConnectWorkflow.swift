import AgentBottleContracts
import Darwin
import Foundation

struct ConnectRequest: Equatable {
    let session: TerminalSession
    let gateTimeout: TimeInterval

    var containerPath: String { session.runtimePath }
}

enum ConnectArgumentParser {
    static func parse(_ arguments: [String]) throws -> ConnectRequest {
        var gateTimeout: TimeInterval = 30
        var positional = arguments[...]
        if positional.first == "--gate-timeout" {
            guard let value = positional.dropFirst().first, let seconds = TimeInterval(value),
                  seconds.isFinite, seconds > 0, seconds <= 30 else {
                throw ConnectError.invalidGateTimeout
            }
            gateTimeout = seconds
            positional = positional.dropFirst(2)
        }

        guard positional.count == 2, positional.first == "--session-file", let path = positional.last else {
            throw ConnectError.freshSessionRequired
        }
        do {
            return ConnectRequest(session: try readSession(at: path), gateTimeout: gateTimeout)
        } catch TerminalSessionError.unsupportedSchemaVersion, TerminalSessionError.expired {
            throw ConnectError.freshSessionRequired
        } catch {
            throw ConnectError.invalidSessionFile
        }
    }

    private static func readSession(at path: String) throws -> TerminalSession {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw TerminalSessionError.invalidSessionFile }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
              information.st_uid == geteuid(), information.st_mode & 0o077 == 0,
              information.st_size <= TerminalSession.maximumFileBytes,
              let data = try file.read(upToCount: TerminalSession.maximumFileBytes + 1) else {
            throw TerminalSessionError.invalidSessionFile
        }
        try file.close()
        return try TerminalSession.decode(data)
    }
}

struct ConnectProcessInvocation {
    let executable: String
    let arguments: [String]
    let timeout: TimeInterval
}

struct ConnectProcessResult {
    let exitCode: Int32
    let output: String
    let timedOut: Bool
    var outputTruncated = false
}

struct ConnectProcessRunner {
    // Setup is noninteractive. Polling the nonblocking pipe keeps a stalled process
    // or an inherited descriptor from holding the foreground terminal past the deadline.
    func run(_ invocation: ConnectProcessInvocation) -> ConnectProcessResult {
        let deadline = ProcessInfo.processInfo.systemUptime + invocation.timeout
        let process = Process()
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let reader = pipe.fileHandleForReading
        let descriptor = reader.fileDescriptor

        do {
            guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try process.run()
        } catch {
            return ConnectProcessResult(exitCode: -1, output: error.localizedDescription, timedOut: false)
        }

        let limit = 4 * 1_024 * 1_024
        var output = Data()
        var truncated = false
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var eof = false
        while true {
            if eof, !process.isRunning {
                return ConnectProcessResult(
                    exitCode: process.terminationStatus, output: String(decoding: output, as: UTF8.self),
                    timedOut: false, outputTruncated: truncated
                )
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                let pid = process.processIdentifier
                _ = kill(-pid, SIGKILL)
                if process.isRunning { _ = kill(pid, SIGKILL) }
                return ConnectProcessResult(
                    exitCode: -1, output: String(decoding: output, as: UTF8.self),
                    timedOut: true, outputTruncated: truncated
                )
            }
            if !eof {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                if count > 0 {
                    let available = limit - output.count
                    truncated = truncated || count > available
                    output.append(contentsOf: buffer.prefix(min(count, available)))
                    continue
                }
                if count == 0 { eof = true }
            }

            var item = pollfd(fd: eof ? -1 : descriptor, events: Int16(POLLIN), revents: 0)
            _ = poll(&item, 1, Int32(min(remaining * 1_000, 50).rounded(.up)))
        }
    }
}

struct ConnectWorkflow {
    func prepare(
        _ request: ConnectRequest,
        runProcess: (ConnectProcessInvocation) -> ConnectProcessResult,
        wait: (TimeInterval) -> Void,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) throws -> ConnectAttachPlan {
        let deadline = now() + request.gateTimeout
        let expected = request.session.containerIdentity
        var retryDelay: TimeInterval = 0.25

        while now() < deadline {
            let result = runProcess(ConnectProcessInvocation(
                executable: request.containerPath,
                arguments: ["inspect", expected.name],
                timeout: min(5, deadline - now())
            ))
            if result.timedOut { throw ConnectError.runtimeCheckFailed("container command timed out") }
            if result.exitCode != 0 {
                let reason = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                throw ConnectError.runtimeCheckFailed(String(reason.prefix(1_024)))
            }
            guard !result.outputTruncated else { throw ConnectError.containerChanged }
            let inspected: [ContainerInspection]
            do {
                inspected = try JSONDecoder().decode([ContainerInspection].self, from: Data(result.output.utf8))
            } catch {
                throw ConnectError.containerChanged
            }
            guard inspected.count == 1, let container = inspected.first,
                  container.identity == expected else {
                throw ConnectError.containerChanged
            }
            if container.status.state == "running", now() < deadline {
                return ConnectAttachPlan.make(for: request)
            }
            let remaining = deadline - now()
            guard remaining > 0 else { break }
            wait(min(retryDelay, remaining))
            retryDelay = min(2, retryDelay * 2)
        }
        throw ConnectError.workspaceNotReady
    }
}

struct ConnectAttachPlan: Equatable {
    let executable: String
    let arguments: [String]

    static func make(
        for request: ConnectRequest,
        term: String = ProcessInfo.processInfo.environment["TERM"] ?? "xterm-256color",
        colorTerm: String? = ProcessInfo.processInfo.environment["COLORTERM"]
    ) -> ConnectAttachPlan {
        // The marker is created only inside an attached guest with a usable TTY and
        // executable. Failed host handoffs leave the same command available to retry.
        let script = #"""
            if [ -n "$1" ] && [ "${AGENTBOTTLE_INSTANCE_ID:-}" != "$1" ]; then
                echo "This Workspace container changed. Open a new session from agentBottle." >&2
                exit 1
            fi
            test -t 0 || { echo "Open this command in an interactive terminal." >&2; exit 1; }
            marker=$2
            case "$3" in
                xterm-ghostty|xterm-kitty) TERM=xterm-256color ;;
                *) TERM=$3 ;;
            esac
            export TERM
            if [ -n "$4" ]; then COLORTERM=$4; export COLORTERM; fi
            shift 4
            tool=$(command -v "$1")
            if [ ! -f "$tool" ] || [ ! -x "$tool" ]; then
                echo "The Workspace executable is unavailable: $1" >&2
                exit 1
            fi
            shift
            if ! mkdir -m 700 "$marker" 2>/dev/null; then
                echo "This session already opened or could not be recorded. Open a new session from agentBottle." >&2
                exit 1
            fi
            "$tool" "$@"
            status=$?
            if [ "$status" -ne 0 ]; then
                echo "Agent exited ($status). Dropping to shell."
                exec /bin/sh
            fi
            """#
        let session = request.session
        let marker = "/tmp/\(AppConstants.sessionMarkerPrefix)\(session.sessionId)"
        let instanceID = session.containerIdentity.incarnation.flatMap(UUID.init(uuidString:))?.uuidString.lowercased() ?? ""

        return ConnectAttachPlan(
            executable: request.containerPath,
            arguments: [
                request.containerPath, "exec", "-it", session.containerName,
                "/bin/sh", "-c", script, "_", instanceID, marker, term, colorTerm ?? "",
            ] + session.command
        )
    }
}

enum ConnectError: Error, LocalizedError, Equatable {
    case invalidGateTimeout
    case freshSessionRequired
    case invalidSessionFile
    case interactiveTerminalRequired
    case runtimeCheckFailed(String)
    case containerChanged
    case workspaceNotReady

    var errorDescription: String? {
        switch self {
        case .invalidGateTimeout: "The gate timeout must be between 0 and 30 seconds."
        case .freshSessionRequired: "Open a new session from agentBottle. This command is no longer supported or has expired."
        case .invalidSessionFile: "This terminal session file is unavailable or invalid. Open a new session from agentBottle."
        case .interactiveTerminalRequired: "Run this command in an interactive terminal."
        case .runtimeCheckFailed(let reason): "Could not verify the Workspace container: \(reason)"
        case .containerChanged: "This Workspace container changed. Open a new session from agentBottle."
        case .workspaceNotReady: "The Workspace is not running. Start it from agentBottle and try again."
        }
    }
}
