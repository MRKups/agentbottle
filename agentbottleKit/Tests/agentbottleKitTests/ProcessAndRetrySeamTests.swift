import Foundation
import Testing
import os
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct ProcessAndRetrySeamTests {
    @Test func processRunnerReturnsTimedOutResultAfterProcessSignalsReadiness() async throws {
        try await confirmation("process started", expectedCount: 1) { processStarted in
            let result = try await ProcessRunner.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf 'started\\n' >&2; exec /bin/sleep 30"],
                timeout: 0.5,
                label: "test",
                onProgress: { line in
                    if line == "started" {
                        processStarted()
                    }
                }
            )

            #expect(result.timedOut)
            #expect(result.exitCode != 0)
        }
    }

    @Test func processRunnerPropagatesStructuredCancellationAfterProcessSignalsReadiness() async throws {
        let startSignal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let clock = ContinuousClock()
        let startedAt = clock.now

        try await confirmation("process started", expectedCount: 1) { processStarted in
            try await withThrowingTaskGroup(of: ProcessRunner.ProcessResult.self) { group in
                group.addTask {
                    defer { startSignal.continuation.finish() }
                    return try await ProcessRunner.runProcess(
                        executableURL: URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", "printf 'started\\n' >&2; exec /bin/sleep 5"],
                        timeout: 8,
                        label: "test",
                        onProgress: { line in
                            if line == "started" {
                                processStarted()
                                startSignal.continuation.yield()
                            }
                        }
                    )
                }

                var iterator = startSignal.stream.makeAsyncIterator()
                let signal: Void? = await iterator.next()
                try #require(signal != nil)
                group.cancelAll()

                do {
                    _ = try await group.next()
                    Issue.record("Expected process execution to be cancelled")
                } catch is CancellationError {
                    #expect(startedAt.duration(to: clock.now) < .seconds(5))
                }
            }
        }
    }

    @Test func processRunnerTimesOutWhenADescendantHoldsOutputOpenAfterTheParentExits() async throws {
        let result = try await ProcessRunner.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "(/bin/sleep 2; printf 'descendant finished\\n') & exit 0"],
            timeout: 0.5,
            label: "test"
        )

        #expect(result.timedOut)
        #expect(result.exitCode == 0)
        #expect(result.stdout.isEmpty)
    }

    @Test func processRunnerDoesNotLaunchAlreadyCancelledWork() async throws {
        let launched = OSAllocatedUnfairLock(initialState: false)

        try await withThrowingTaskGroup(of: ProcessRunner.ProcessResult.self) { group in
            group.cancelAll()
            group.addTask {
                try await ProcessRunner.runProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "printf launched >&2; exec /bin/sleep 2"],
                    timeout: 1,
                    label: "test",
                    onProgress: { _ in
                        launched.withLock { $0 = true }
                    }
                )
            }

            do {
                _ = try await group.next()
                Issue.record("Expected cancelled work to stop before launch")
            } catch is CancellationError {
                // The task was cancelled before it entered the runner.
            }
        }

        #expect(!launched.withLock { $0 })
    }

    @Test func buildOutputIsBoundedWithoutLosingTheExitStatusOrFinalDiagnostic() async throws {
        let progress = OSAllocatedUnfairLock(initialState: [String]())
        let result = try await ProcessRunner.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", """
            /bin/dd if=/dev/zero bs=65536 count=8 2>/dev/null | /usr/bin/tr '\\000' x >&2
            printf '\\nlast build diagnostic\\n' >&2
            exit 7
            """],
            timeout: 5,
            label: "test",
            onProgress: { line in progress.withLock { $0.append(line) } }
        )

        #expect(!result.timedOut)
        #expect(result.exitCode == 7)
        #expect(result.stderrTruncated)
        #expect(result.stderr.utf8.count < 256 * 1_024)
        #expect(result.stderr.hasSuffix("last build diagnostic\n"))
        let lines = progress.withLock { $0 }
        #expect(lines.first?.hasSuffix("[line shortened]") == true)
        #expect(lines.contains("last build diagnostic"))
    }

    @Test(arguments: [false, true])
    func buildPassesExplicitBuildArgumentsBeforeContext(includeBuildArguments: Bool) async throws {
        let recorder = ProcessCallRecorder()
        let executor = ProcessExecutor { executableURL, arguments, timeout, _, _ in
            await recorder.record(
                .init(
                    executablePath: executableURL.path,
                    arguments: arguments,
                    timeout: timeout
                )
            )
            return ProcessRunner.ProcessResult(
                stdout: "built\n",
                stderr: "",
                exitCode: 0,
                terminationReason: .exit
            )
        }
        let service = ContainerService(containerPath: "/tmp/container", processExecutor: executor)

        let buildArguments = includeBuildArguments
            ? ["AGENTBOTTLE_BUILD_TOKEN": "fresh-token", "EXAMPLE": "value with spaces"] : [:]
        let transcript = try await service.build(
            tag: "example:latest",
            dockerfilePath: "/tmp/Dockerfile",
            contextDir: "/tmp/context",
            buildArguments: buildArguments
        )

        #expect(transcript.succeeded)
        #expect(transcript.stdout == "built\n")
        let calls = await recorder.calls()
        #expect(calls.count == 1)
        let call = try #require(calls.first)
        #expect(call.executablePath == "/tmp/container")
        #expect(call.timeout == 1_800)
        let prefix = ["build", "-t", "example:latest", "-f", "/tmp/Dockerfile"]
        #expect(call.arguments.starts(with: prefix))
        #expect(call.arguments.last == "/tmp/context")
        let flags = Array(call.arguments.dropFirst(prefix.count).dropLast())
        if includeBuildArguments {
            let token = ["--build-arg", "AGENTBOTTLE_BUILD_TOKEN=fresh-token"]
            let example = ["--build-arg", "EXAMPLE=value with spaces"]
            #expect(flags == token + example || flags == example + token)
        } else {
            #expect(flags.isEmpty)
        }
    }

    @Test func toolReadinessUsesInjectedProcessExecutorAndDelay() async throws {
        let check = RecipeToolCheck(executable: "/usr/local/bin/example", detectionCommand: "/usr/local/bin/example --version")
        let script = ToolReadinessScript(check: check)
        let delays = DelayRecorder()
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            await script.execute(arguments: arguments)
        }
        let retryDelay = RetryDelay { interval in
            await delays.record(interval)
        }
        let service = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: executor,
            retryDelay: retryDelay
        )

        try await service.waitForTool(name: "agentbottle-test", check: check)

        #expect(await script.toolProbeCount() == 2)
        #expect(await delays.intervals() == [0.5])
    }

    @Test func readinessPropagatesContainerFailuresWithoutRetrying() async throws {
        let recorder = ProcessCallRecorder()
        let executor = ProcessExecutor { executableURL, arguments, timeout, _, _ in
            await recorder.record(
                .init(
                    executablePath: executableURL.path,
                    arguments: arguments,
                    timeout: timeout
                )
            )
            return failure(stderr: "The container service is not running.")
        }
        let service = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: executor,
            retryDelay: RetryDelay { _ in Issue.record("A failed list command should not be retried") }
        )

        do {
            _ = try await service.waitForReady(name: "agentbottle-test", maxRetries: 3)
            Issue.record("Expected the container runtime failure to be surfaced")
        } catch let error as Workspace.WorkspaceError {
            #expect(error == .containerCommandFailed(
                command: "container ls",
                reason: "The container service is not running."
            ))
        }

        #expect(await recorder.calls() == [
            .init(
                executablePath: "/tmp/container",
                arguments: ["ls", "--all", "--format", "json"],
                timeout: 3
            ),
        ])
    }

    @Test(arguments: [
        (["NO", "YES"], [0.5], true),
        (["NO", "NO", "NO"], [0.5, 1], false),
    ])
    func sessionMarkerConfirmationRetriesWithinItsBudget(
        outputs: [String], expectedDelays: [TimeInterval], expectedConfirmation: Bool
    ) async throws {
        let script = SessionMarkerScript(outputs: outputs)
        let delays = DelayRecorder()
        let executor = ProcessExecutor { _, arguments, timeout, _, _ in
            #expect(timeout == 2)
            return await script.execute(arguments: arguments)
        }
        let retryDelay = RetryDelay { interval in
            await delays.record(interval)
        }
        let service = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: executor,
            retryDelay: retryDelay
        )

        let confirmed = try await service.waitForSessionMarker(
            name: "agentbottle-test",
            sessionID: "0123456789abcdef0123456789abcdef"
        )

        #expect(confirmed == expectedConfirmation)
        #expect(await script.probeCount() == outputs.count)
        #expect(await script.argumentsMatched())
        #expect(await delays.intervals() == expectedDelays)
    }

    @Test func daemonStartUsesInjectedProcessExecutorAndDelay() async throws {
        let script = ServiceStartScript()
        let delays = DelayRecorder()
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            await script.execute(arguments: arguments)
        }
        let retryDelay = RetryDelay { interval in
            await delays.record(interval)
        }
        let containerService = ContainerService(
            containerPath: "/bin/sh",
            processExecutor: executor
        )
        let checker = SystemServiceChecker(
            containerService: containerService,
            retryDelay: retryDelay
        )

        try await checker.startService()

        #expect(await script.startCount() == 1)
        #expect(await script.versionCheckCount() == 2)
        #expect(await delays.intervals() == [2])
    }

    @Test func readinessStopsAfterItsDefaultBackoffBudget() async {
        let calls = ProcessCallRecorder()
        let waits = DelayRecorder()
        let runtime: any ContainerRuntimePort = ContainerService(
            containerPath: "/bin/sh",
            processExecutor: ProcessExecutor { executableURL, arguments, timeout, _, _ in
                await calls.record(ProcessCall(
                    executablePath: executableURL.path,
                    arguments: arguments,
                    timeout: timeout
                ))
                return success(stdout: "[{\"id\":\"agentbottle-test\",\"status\":{\"state\":\"stopped\"}}]")
            },
            retryDelay: RetryDelay { await waits.record($0) }
        )

        await #expect(throws: Workspace.WorkspaceError.self) {
            try await runtime.waitForReady(name: "agentbottle-test", onProgress: nil)
        }
        let probes = await calls.calls()
        #expect(probes.count == 15)
        #expect(probes.allSatisfy { $0.arguments == ["ls", "--all", "--format", "json"] && $0.timeout == 3 })
        #expect(await waits.intervals() == [0.5, 1, 2] + Array(repeating: 4, count: 11))
    }

    @Test func readinessRejectsNonpositiveRetriesAndPropagatesFinalAttemptCancellation() async {
        let probes = ContainerReadinessProbes(retryDelay: RetryDelay { _ in
            Issue.record("Unexpected wait")
        })

        for count in [0, -3] {
            await #expect(throws: Workspace.WorkspaceError.self) {
                try await probes.waitForReady(
                    name: "invalid-retries",
                    maxRetries: count,
                    isRunning: {
                        Issue.record("Unexpected runtime probe")
                        return true
                    },
                    execCommand: { _, _ in
                        Issue.record("Unexpected guest command")
                        return "ready"
                    }
                )
            }
        }

        await #expect(throws: CancellationError.self) {
            _ = try await probes.waitForReady(
                name: "cancel-final-attempt",
                maxRetries: 1,
                isRunning: { true },
                execCommand: { _, _ in throw CancellationError() }
            )
        }
    }

    @Test func waitForToolPropagatesCancellationOnFinalRetryAttempt() async throws {
        let probes = ContainerReadinessProbes(retryDelay: RetryDelay { _ in })
        let attempts = AttemptCounter()

        await #expect(throws: CancellationError.self) {
            try await probes.waitForTool(
                name: "tool-final-cancel",
                check: RecipeToolCheck(executable: "example"),
                isRunning: { true },
                execCommand: { _, _ in
                    let attempt = await attempts.increment()
                    if attempt == 8 {
                        throw CancellationError()
                    }
                    throw Workspace.WorkspaceError.toolNotReady(tool: "example")
                }
            )
        }

        #expect(await attempts.value() == 8)
    }
}

private actor AttemptCounter {
    private var count = 0
    func increment() -> Int {
        count += 1
        return count
    }
    func value() -> Int { count }
}

private struct ProcessCall: Sendable, Equatable {
    let executablePath: String
    let arguments: [String]
    let timeout: TimeInterval
}

private actor ProcessCallRecorder {
    private var recordedCalls: [ProcessCall] = []

    func record(_ call: ProcessCall) {
        recordedCalls.append(call)
    }

    func calls() -> [ProcessCall] {
        recordedCalls
    }
}

private actor DelayRecorder {
    private var recordedIntervals: [TimeInterval] = []

    func record(_ interval: TimeInterval) {
        recordedIntervals.append(interval)
    }

    func intervals() -> [TimeInterval] {
        recordedIntervals
    }
}

private actor ToolReadinessScript {
    let check: RecipeToolCheck
    private var probeCount = 0

    init(check: RecipeToolCheck) {
        self.check = check
    }

    func execute(arguments: [String]) -> ProcessRunner.ProcessResult {
        if arguments == ["ls", "--all", "--format", "json"] {
            return success(stdout: "[{\"id\":\"agentbottle-test\",\"status\":{\"state\":\"running\"}}]")
        }

        if arguments == ["exec", "agentbottle-test"] + check.readinessArguments {
            probeCount += 1
            if probeCount == 1 {
                return failure(stderr: "detection command failed")
            }
            return success(stdout: "/usr/local/bin/example\n")
        }

        return failure(stderr: "unexpected command: \(arguments.joined(separator: " "))")
    }

    func toolProbeCount() -> Int {
        probeCount
    }
}

private actor SessionMarkerScript {
    private var outputs: [String]
    private var count = 0
    private var didReceiveExpectedArguments = true

    init(outputs: [String]) {
        self.outputs = outputs
    }

    func execute(arguments: [String]) -> ProcessRunner.ProcessResult {
        count += 1
        let markerPath = "/tmp/ab_sess_0123456789abcdef0123456789abcdef"
        didReceiveExpectedArguments = didReceiveExpectedArguments && arguments == [
            "exec", "agentbottle-test", "sh", "-c",
            "if test -d \"$1\"; then echo YES; else echo NO; fi; exit 0",
            "_", markerPath,
        ]
        guard !outputs.isEmpty else { return failure(stderr: "unexpected extra marker probe") }
        return success(stdout: "\(outputs.removeFirst())\n")
    }

    func probeCount() -> Int {
        count
    }

    func argumentsMatched() -> Bool {
        didReceiveExpectedArguments
    }
}

private actor ServiceStartScript {
    private var starts = 0
    private var versionChecks = 0

    func execute(arguments: [String]) -> ProcessRunner.ProcessResult {
        if arguments == ["system", "start", "--disable-kernel-install"] {
            starts += 1
            return success()
        }

        if arguments == ["ls", "--all", "--format", "json"] {
            return success(stdout: "[]")
        }

        if arguments == ["system", "version", "--format", "json"] {
            versionChecks += 1
            let serverVersion = versionChecks == 1 ? "0.9.0" : "1.0.0"
            return success(stdout: "{\"client\":{\"version\":\"1.0.0\"},\"server\":{\"version\":\"\(serverVersion)\"}}")
        }

        return failure(stderr: "unexpected command: \(arguments.joined(separator: " "))")
    }

    func startCount() -> Int {
        starts
    }

    func versionCheckCount() -> Int {
        versionChecks
    }
}

private func success(stdout: String = "") -> ProcessRunner.ProcessResult {
    ProcessRunner.ProcessResult(stdout: stdout, stderr: "", exitCode: 0, terminationReason: .exit)
}

private func failure(stderr: String) -> ProcessRunner.ProcessResult {
    ProcessRunner.ProcessResult(stdout: "", stderr: stderr, exitCode: 1, terminationReason: .exit)
}
