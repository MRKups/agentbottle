import Foundation
import Testing
@testable import AgentBottleContracts

@Suite struct TerminalFloorScriptTests {
    @Test func renderedScriptPassesExactArgumentsToHelperForSpecialCharacterPaths() throws {
        let directory = try makeTerminalFloorTemporaryDirectory()
        defer { removeTerminalFloorTemporaryDirectory(directory) }

        let helperURL = directory.appendingPathComponent("fake helper's $&;[]", isDirectory: false)
        let sessionDirectory = directory.appendingPathComponent("session files' $&;[]", isDirectory: true)
        let sessionURL = sessionDirectory.appendingPathComponent("session file's $&;[].json", isDirectory: false)
        let capturedArgumentsURL = directory.appendingPathComponent("captured-arguments", isDirectory: false)
        let scriptURL = directory.appendingPathComponent("launch.command", isDirectory: false)

        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        try """
        #!/bin/sh
        for argument in "$@"; do
            printf '%s\n' "$argument"
        done > "$CAPTURE_PATH"
        """.write(to: helperURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: helperURL.path
        )
        try TerminalFloorScript.render(
            helperPath: helperURL.path,
            sessionFilePath: sessionURL.path
        ).write(to: scriptURL, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [scriptURL.path]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["CAPTURE_PATH": capturedArgumentsURL.path],
            uniquingKeysWith: { _, replacement in replacement }
        )
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        guard process.terminationStatus == 0 else { return }

        let captured = try String(contentsOf: capturedArgumentsURL, encoding: .utf8)
        let arguments = captured
            .split(separator: "\n", omittingEmptySubsequences: false)
            .dropLast()
            .map(String.init)

        #expect(arguments == [
            "connect",
            "--gate-timeout",
            "3",
            "--session-file",
            sessionURL.path,
        ])
    }
}

@Suite struct TerminalSessionTests {
    private func identity(named name: String = "agentbottle-a1b2c3d4") -> ContainerInstanceIdentity {
        ContainerRuntimeInfo(
            name: name, state: .running, workspaceLabel: "12345678-0000-0000-0000-000000000000",
            incarnation: "87654321-0000-0000-0000-000000000000"
        ).identity
    }

    @Test func sessionValidationRejectsInvalidCommandArguments() {
        #expect(throws: TerminalSessionError.invalidCommand) {
            _ = try TerminalSession(
                containerIdentity: identity(),
                runtimePath: "/usr/local/bin/container",
                sessionId: "0123456789abcdef0123456789abcdef",
                command: ["tool", ""]
            )
        }
    }

    @Test func sessionValidationRejectsNamesThatAreCLIOptions() {
        #expect(throws: TerminalSessionError.invalidContainerName) {
            _ = try TerminalSession(
                containerIdentity: identity(named: "--example"),
                runtimePath: "/usr/local/bin/container",
                sessionId: "0123456789abcdef0123456789abcdef",
                command: ["tool"]
            )
        }
    }

    @Test func nativeRungsReceiveOnlySessionFileHelperArguments() {
        let arguments = TerminalLaunchPlan.helperArguments(sessionFilePath: "/private/tmp/session.json")

        #expect(arguments == ["connect", "--gate-timeout", "3", "--session-file", "/private/tmp/session.json"])
        #expect(TerminalLaunchPlan.rungs(for: .ghostty) == [.native, .terminalAppFloor, .clipboard])
        #expect(TerminalLaunchPlan.rungs(for: .wezterm) == [.native, .terminalAppFloor, .clipboard])
        #expect(TerminalLaunchPlan.rungs(for: .rex) == [.native, .terminalAppFloor, .clipboard])
        #expect(TerminalLaunchPlan.rungs(for: .terminal) == [.terminalAppFloor, .clipboard])
    }

}

private func makeTerminalFloorTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentbottle-terminal-floor-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func removeTerminalFloorTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Could not remove terminal floor test directory: \(error.localizedDescription)")
    }
}
