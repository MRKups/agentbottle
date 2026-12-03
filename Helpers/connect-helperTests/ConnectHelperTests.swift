import AgentBottleContracts
import AgentBottleRuntime
import Foundation
import Testing

@Suite("Connect helper workflow")
struct ConnectHelperTests {
    private let sessionID = "0123456789abcdef0123456789abcdef"
    private let containerName = "agentbottle-A1B2C3D4"
    private let workspaceID = "a1b2c3d4-0000-0000-0000-000000000000"
    private let instanceID = "f1e2d3c4-0000-0000-0000-000000000000"

    @Test func verifiesTheExactRunningGuestBeforeHandoff() throws {
        let request = try makeRequest()
        var calls: [ConnectProcessInvocation] = []
        let plan = try ConnectWorkflow().prepare(
            request,
            runProcess: { invocation in
                calls.append(invocation)
                return ConnectProcessResult(exitCode: 0, output: inspectJSON(), timedOut: false)
            },
            wait: { _ in Issue.record("The verified guest is already running") },
            now: { 0 }
        )
        #expect(calls.map(\.arguments) == [["inspect", containerName]])
        #expect(calls.map(\.timeout) == [5])
        #expect(plan == ConnectAttachPlan.make(for: request))
    }

    @Test func refusesAReplacementEvenWhenItsWorkspaceLabelMatches() throws {
        let request = try makeRequest()
        #expect(throws: ConnectError.containerChanged) {
            try ConnectWorkflow().prepare(
                request,
                runProcess: { _ in
                    ConnectProcessResult(
                        exitCode: 0,
                        output: inspectJSON(instance: "e1e2d3c4-0000-0000-0000-000000000001"),
                        timedOut: false
                    )
                },
                wait: { _ in Issue.record("A mismatched guest must not be retried") }
            )
        }
    }

    @Test func refusesTruncatedOrTimedOutInspectionEvenWithAValidPayload() throws {
        let request = try makeRequest()
        for (result, expected) in [
            (ConnectProcessResult(exitCode: 0, output: inspectJSON(), timedOut: false, outputTruncated: true),
             ConnectError.containerChanged),
            (ConnectProcessResult(exitCode: 0, output: inspectJSON(), timedOut: true),
             ConnectError.runtimeCheckFailed("container command timed out")),
        ] {
            #expect(throws: expected) {
                try ConnectWorkflow().prepare(request, runProcess: { _ in result }, wait: { _ in })
            }
        }
    }

    @Test func runningStateRetriesHonorTheRemainingGateBudget() throws {
        let request = try makeRequest(gateTimeout: 1)
        var elapsed = 0.0
        var timeouts: [TimeInterval] = []
        var delays: [TimeInterval] = []
        #expect(throws: ConnectError.workspaceNotReady) {
            try ConnectWorkflow().prepare(
                request,
                runProcess: { invocation in
                    timeouts.append(invocation.timeout)
                    return ConnectProcessResult(exitCode: 0, output: inspectJSON(state: "stopped"), timedOut: false)
                },
                wait: { delay in
                    delays.append(delay)
                    elapsed += delay
                },
                now: { elapsed }
            )
        }
        #expect(timeouts == [1, 0.75, 0.25])
        #expect(delays == [0.25, 0.5, 0.25])
    }

    @Test func deadlineDoesNotWaitForAnUnresponsiveSetupCommand() {
        let startedAt = ContinuousClock.now
        let result = ConnectProcessRunner().run(ConnectProcessInvocation(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'started\\n'; (exec /bin/sleep 10) & exit 0"],
            timeout: 0.5
        ))
        #expect(result.timedOut)
        #expect(result.output == "started\n")
        #expect(startedAt.duration(to: .now) < .seconds(2))
    }

    @Test func drainsVerboseDiagnostics() {
        let result = ConnectProcessRunner().run(ConnectProcessInvocation(
            executable: "/bin/sh",
            arguments: ["-c", "/usr/bin/yes diagnostic | /usr/bin/head -n 8000 >&2; exit 7"],
            timeout: 5
        ))
        #expect(!result.timedOut)
        #expect(!result.outputTruncated)
        #expect(result.exitCode == 7)
        #expect(result.output == String(repeating: "diagnostic\n", count: 8_000))
    }

    @Test(arguments: ["0", "nan", "30.1"])
    func rejectsInvalidGateTimeouts(_ timeout: String) {
        #expect(throws: ConnectError.invalidGateTimeout) {
            try ConnectArgumentParser.parse(["--gate-timeout", timeout, "--session-file", "/unused"])
        }
    }

    @Test(arguments: [1, 99])
    func refusesSessionFilesWithoutCurrentIdentitySchema(_ schema: Int) throws {
        let data: Data
        if schema == 1 {
            data = Data("""
            {"command":["tool"],"containerName":"\(containerName)","containerPath":"/usr/local/bin/container","schemaVersion":1,"sessionId":"\(sessionID)"}
            """.utf8)
        } else {
            let encoded = try makeRequest().session.encoded()
            var file = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            file["schemaVersion"] = schema
            data = try JSONSerialization.data(withJSONObject: file)
        }
        try withSessionFile(data) { path in
            #expect(throws: ConnectError.freshSessionRequired) {
                try ConnectArgumentParser.parse(["--session-file", path])
            }
        }
    }

    @Test(arguments: [3.0, 30.0])
    func sessionFilePreservesIdentityAndArgumentBoundaries(gateTimeout: TimeInterval) throws {
        let request = try makeRequest(
            command: ["tool", "argument with spaces", "quote'\"", "$literal", "line one\nline two"],
            gateTimeout: gateTimeout
        )
        try withSessionFile(request.session.encoded()) { path in
            let parsed = try ConnectArgumentParser.parse(["--gate-timeout", String(gateTimeout), "--session-file", path])
            #expect(parsed == request)
        }
    }

    @Test func sessionFileCannotChooseAnArbitraryHostExecutable() throws {
        let request = try makeRequest()
        var file = try #require(JSONSerialization.jsonObject(with: request.session.encoded()) as? [String: Any])
        file["runtimePath"] = "/bin/sh"
        try withSessionFile(JSONSerialization.data(withJSONObject: file)) { path in
            #expect(throws: ConnectError.invalidSessionFile) {
                try ConnectArgumentParser.parse(["--session-file", path])
            }
        }
    }

    enum AttachmentCase: Sendable {
        case ready, changedGuest, noTerminal, missingTool
    }

    @Test(arguments: [AttachmentCase.ready, .changedGuest, .noTerminal, .missingTool])
    func attachOnlyAcknowledgesAUsableGuestAndPreservesArguments(scenario: AttachmentCase) throws {
        let directory = URL.temporaryDirectory.appending(path: "agentbottle-attach-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("Could not remove attach fixture: \(error.localizedDescription)")
            }
        }
        let marker = directory.appending(path: "attached")
        let tool = directory.appending(path: "fixture tool")
        let toolScript = #"""
        #!/bin/sh
        test -d "$TEST_ATTACH_MARKER" || exit 7
        printf 'fixture args:'
        printf '<%s>' "$@"
        printf '\n'
        """#
        guard FileManager.default.createFile(
            atPath: tool.path, contents: Data(toolScript.utf8), attributes: [.posixPermissions: 0o700]
        ) else { throw CocoaError(.fileWriteUnknown) }

        let toolPath = scenario == .missingTool ? directory.appending(path: "missing").path : tool.path
        let request = try makeRequest(command: [toolPath, "argument with spaces", "$literal"])
        let term = "term with \"quotes\""
        let colorTerm = "color with 'quotes'"
        let plan = ConnectAttachPlan.make(for: request, term: term, colorTerm: colorTerm)
        #expect(plan.executable == "/usr/local/bin/container")
        let script = try #require(plan.arguments.dropFirst(6).first)
        #expect(plan.arguments == [
            plan.executable, "exec", "-it", containerName, "/bin/sh", "-c",
            script, "_", instanceID, "/tmp/ab_sess_\(sessionID)", term, colorTerm,
        ] + request.session.command)

        // Run the guest shell locally. Substitute only the marker's temporary location.
        let guestInstance = scenario == .changedGuest ? "another-instance" : instanceID
        let shell = [
            "AGENTBOTTLE_INSTANCE_ID=\(guestInstance)", "TEST_ATTACH_MARKER=\(marker.path)",
            "/bin/sh", "-c", script, "_", instanceID, marker.path, term, colorTerm,
        ] + request.session.command
        let invocation = scenario == .noTerminal
            ? ConnectProcessInvocation(executable: "/usr/bin/env", arguments: shell, timeout: 3)
            : ConnectProcessInvocation(
                executable: "/usr/bin/script", arguments: ["-q", "/dev/null", "/usr/bin/env"] + shell, timeout: 3
            )
        let result = ConnectProcessRunner().run(invocation)
        #expect(!result.timedOut)
        let output = result.output.replacingOccurrences(of: "\r", with: "")
        let hasMarker = FileManager.default.fileExists(atPath: marker.path)
        let receipt = "fixture args:<argument with spaces><$literal>\n"
        switch scenario {
        case .ready:
            #expect(hasMarker)
            #expect(output.contains(receipt))
        case .changedGuest:
            #expect(!hasMarker)
            #expect(output.contains("This Workspace container changed"))
        case .noTerminal:
            #expect(!hasMarker)
            #expect(output.contains("Open this command in an interactive terminal"))
        case .missingTool:
            #expect(!hasMarker)
            #expect(output.contains("The Workspace executable is unavailable"))
        }
    }

    @Test func builtHelperRejectsCommandsWithoutAVerifiedSessionFile() async throws {
        let oldArguments = [containerName, sessionID, "/usr/local/bin/container", "tool"]
        #expect(throws: ConnectError.freshSessionRequired) {
            try ConnectArgumentParser.parse(oldArguments)
        }
        let result = try await ProcessRunner.runProcess(
            executableURL: Bundle(for: ConnectHelperTestBundleToken.self)
                .bundleURL.deletingLastPathComponent().appendingPathComponent("agentbottle"),
            arguments: ["connect"] + oldArguments,
            timeout: 3,
            label: "connect-helper test"
        )
        #expect(!result.timedOut)
        #expect(result.exitCode == 1)
        #expect(result.stderr == "agentbottle: \(ConnectError.freshSessionRequired.localizedDescription)\n")
    }

    private func inspectJSON(instance: String? = nil, state: String = "running") -> String {
        """
        [{"id":"\(containerName)","status":{"state":"\(state)"},"configuration":{
            "labels":{"com.michalkups.agentbottle.workspace-id":"\(workspaceID)",
                      "com.michalkups.agentbottle.instance-id":"\(instance ?? instanceID)"},
            "image":{"reference":"agentbottle/fixture:\(workspaceID)"}
        }}]
        """
    }

    private func makeRequest(command: [String] = ["tool"], gateTimeout: TimeInterval = 30) throws -> ConnectRequest {
        let identity = ContainerRuntimeInfo(
            name: containerName, state: .running, workspaceLabel: workspaceID,
            imageReference: "agentbottle/fixture:\(workspaceID)", incarnation: instanceID
        ).identity
        return ConnectRequest(
            session: try TerminalSession(
                containerIdentity: identity, runtimePath: "/usr/local/bin/container", sessionId: sessionID, command: command
            ),
            gateTimeout: gateTimeout
        )
    }

    private func withSessionFile(_ data: Data, body: (String) throws -> Void) throws {
        let url = URL.temporaryDirectory.appending(path: "agentbottle-helper-\(UUID().uuidString).json")
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                Issue.record("Could not remove the session fixture: \(error.localizedDescription)")
            }
        }
        try body(url.path)
    }
}

private final class ConnectHelperTestBundleToken: NSObject {}
