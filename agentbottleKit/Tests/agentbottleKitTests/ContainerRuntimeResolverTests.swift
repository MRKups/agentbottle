import Foundation
import os
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct ContainerRuntimeResolverTests {
    @Test func resolverUsesFirstSupportedDirectPathAndVerifiesVersion() async throws {
        let supportedPaths = [
            "/opt/homebrew/bin/container",
            "/opt/homebrew/opt/container/bin/container",
            "/usr/local/bin/container",
            "/usr/local/opt/container/bin/container",
        ]
        let probes = OSAllocatedUnfairLock(initialState: [String]())
        let recorder = RuntimeCallRecorder()
        let resolver = ContainerRuntimeResolver(
            isExecutable: { path in
                probes.withLock { $0.append(path) }
                return supportedPaths.dropFirst().contains(path)
            },
            resolveSymlinks: { $0 },
            processExecutor: ProcessExecutor { executableURL, arguments, timeout, label, _ in
                await recorder.record(executableURL: executableURL, arguments: arguments, timeout: timeout, label: label)
                return runtimeSuccess(stdout: "container version 1.7.0\n")
            }
        )

        let runtime = try await resolver.resolve(timeout: 4)

        #expect(probes.withLock { $0 } == supportedPaths)
        #expect(runtime.executableURL.path == supportedPaths[1])
        #expect(runtime.version == ContainerRuntimeVersion(major: 1, minor: 7, patch: 0))
        let calls = await recorder.calls()
        #expect(calls.map(\.path) == [supportedPaths[1]])
        #expect(calls.map(\.arguments) == [["--version"]])
        #expect(calls.map(\.timeout) == [4])
    }

    @Test(arguments: ["1.0", "+1.0.0"])
    func resolverRejectsMalformedVersions(version: String) async {
        let output = "container version \(version)"
        let resolver = ContainerRuntimeResolver(
            candidatePaths: ["/supported/container"],
            isExecutable: { _ in true },
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                runtimeSuccess(stdout: "\(output)\n")
            }
        )

        await #expect(throws: ContainerRuntimeResolutionError.invalidVersion(
            path: "/supported/container",
            output: output
        )) {
            _ = try await resolver.resolve()
        }
    }

    @Test func resolverRejectsVersionsBelowTheMinimum() async {
        #expect(ContainerRuntimeVersion.minimum == ContainerRuntimeVersion(major: 1, minor: 7, patch: 0))

        let resolver = ContainerRuntimeResolver(
            candidatePaths: ["/supported/container"],
            isExecutable: { _ in true },
            resolveSymlinks: { $0 },
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                runtimeSuccess(stdout: "container version 1.6.1")
            }
        )

        await #expect(throws: ContainerRuntimeResolutionError.unsupportedVersion(
            ContainerRuntimeUnsupportedVersion(
                executableURL: URL(fileURLWithPath: "/supported/container"),
                installedVersion: ContainerRuntimeVersion(major: 1, minor: 6, patch: 1),
                minimumVersion: ContainerRuntimeVersion(major: 1, minor: 7, patch: 0),
                installationSource: .unknown,
                alternateInstallations: []
            )
        )) {
            _ = try await resolver.resolve()
        }
    }

    @Test func resolverDetectsInstallerPackage() async throws {
        let resolver = ContainerRuntimeResolver(
            candidatePaths: ["/usr/local/bin/container"],
            isExecutable: { $0 == "/usr/local/bin/container" },
            resolveSymlinks: { $0 },
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                runtimeSuccess(stdout: "container version 1.7.1\n")
            }
        )
        #expect(try await resolver.resolve().installationSource == .installerPackage)
    }

    @Test func resolverDetectsHomebrewAndOnlyListsDistinctAlternates() async throws {
        let primary = "/usr/local/bin/container"
        let alias = "/usr/local/opt/container/bin/container"
        let alternate = "/opt/homebrew/bin/container"
        let resolver = ContainerRuntimeResolver(
            candidatePaths: [primary, alias, alternate],
            isExecutable: { _ in true },
            resolveSymlinks: { path in
                if path == primary || path == alias {
                    return "/usr/local/Cellar/container/1.7.1/bin/container"
                }
                return path
            },
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                runtimeSuccess(stdout: "container version 1.7.1\n")
            }
        )

        let runtime = try await resolver.resolve()

        #expect(runtime.executableURL.path == primary)
        #expect(runtime.installationSource == .homebrew)
        #expect(runtime.alternateInstallations == [URL(fileURLWithPath: alternate)])
    }

    @Test func upgradeGuidanceMatchesInstallationSource() {
        let homebrew = ContainerRuntimeUpgradeGuidance.forUpgrade(source: .homebrew)
        #expect(homebrew.terminalCommand == "container system stop && brew upgrade container && container system start")
        #expect(homebrew.terminalCommandLabel != nil)

        let installer = ContainerRuntimeUpgradeGuidance.forUpgrade(source: .installerPackage)
        #expect(installer.terminalCommand == nil)
        #expect(installer.terminalCommandLabel == nil)

        let unknown = ContainerRuntimeUpgradeGuidance.forUpgrade(source: .unknown)
        #expect(unknown.terminalCommand == nil)
        #expect(unknown.terminalCommandLabel == nil)
    }

    @Test func resolverPropagatesCancellation() async {
        let resolver = ContainerRuntimeResolver(
            candidatePaths: ["/supported/container"],
            isExecutable: { _ in true },
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                throw CancellationError()
            }
        )

        await #expect(throws: CancellationError.self) {
            _ = try await resolver.resolve()
        }
    }

    @Test(arguments: [
        (#"{"client":{"version":"1.7.3"},"server":{"version":"1.7.2"}}"#, 3, 2),
        (#"[{"appName":"container-apiserver","version":"container-apiserver version 1.7.2 (build: release)"},{"appName":"container","version":"1.7.3"}]"#, 3, 2),
        (#"[{"appName":"container","version":"1.7.1"},{"appName":"container-apiserver","version":"container-apiserver version 1.7.1 (build: release)"}]"#, 1, 1),
    ])
    func controlPlaneProbeDecodesVersionDialects(output: String, clientPatch: Int, serverPatch: Int) async throws {
        let recorder = RuntimeCallRecorder()
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { executableURL, arguments, timeout, label, _ in
                await recorder.record(executableURL: executableURL, arguments: arguments, timeout: timeout, label: label)
                switch arguments {
                case ["ls", "--all", "--format", "json"]:
                    return runtimeSuccess(stdout: "[]")
                case ["system", "version", "--format", "json"]:
                    return runtimeSuccess(stdout: output)
                default:
                    return runtimeFailure(stderr: "unexpected command")
                }
            }
        )

        let probe = try await service.probeControlPlane(timeout: 2)

        #expect(probe.clientVersion == ContainerRuntimeVersion(major: 1, minor: 7, patch: clientPatch))
        #expect(probe.serverVersion == ContainerRuntimeVersion(major: 1, minor: 7, patch: serverPatch))
        #expect(probe.hasVersionSkew == (clientPatch != serverPatch))
        #expect(await recorder.calls().map(\.timeout) == [2, 2])
    }

    @Test func controlPlaneProbePropagatesCancellation() async {
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                throw CancellationError()
            }
        )

        await #expect(throws: CancellationError.self) {
            _ = try await service.probeControlPlane()
        }
    }

    @Test(arguments: [
        (#"{"status":"running","paths":{"appRoot":"/tmp/container root"},"appRoot":"/tmp/legacy"}"#, "/tmp/container root"),
        (#"{"status":"running","appRoot":"/tmp/legacy"}"#, "/tmp/legacy"),
    ])
    func systemStatusReadsCurrentAndLegacyRuntimeRoots(output: String, root: String) async throws {
        let recorder = RuntimeCallRecorder()
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { executableURL, arguments, timeout, label, _ in
                await recorder.record(executableURL: executableURL, arguments: arguments, timeout: timeout, label: label)
                return runtimeSuccess(stdout: output)
            }
        )

        let status = try await service.systemStatus(timeout: 2)

        #expect(status.state == .running)
        #expect(status.appRoot == URL(fileURLWithPath: root, isDirectory: true))
        #expect(await recorder.calls() == [
            .init(path: "/supported/container", arguments: ["system", "status", "--format", "json"], timeout: 2, label: "app"),
        ])
    }

    @Test(arguments: [
        #"{"status":"running","paths":{}}"#,
        #"{"status":"running","appRoot":"relative"}"#,
    ])
    func systemStatusRejectsInvalidRuntimeRoots(output: String) async {
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                runtimeSuccess(stdout: output)
            }
        )

        await #expect(throws: ContainerSystemStatusError.invalidResponse(output: output)) {
            _ = try await service.systemStatus()
        }
    }

    @Test func systemStatusPreservesKnownNonrunningStates() async throws {
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                ProcessRunner.ProcessResult(
                    stdout: "{\"client\":{\"version\":\"1.4.1\"},\"host\":{\"architecture\":\"arm64\"},\"status\":\"unregistered\"}",
                    stderr: "",
                    exitCode: 1,
                    terminationReason: .exit
                )
            }
        )

        let status = try await service.systemStatus()

        #expect(status.state == .unregistered)
        #expect(status.appRoot == nil)
    }

    @Test func systemPropertiesReadsConfiguredRecommendedKernel() async throws {
        let recorder = RuntimeCallRecorder()
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { executableURL, arguments, timeout, label, _ in
                await recorder.record(executableURL: executableURL, arguments: arguments, timeout: timeout, label: label)
                return runtimeSuccess(stdout: """
                {"kernel":{"binaryPath":"opt/kata/share/kata-containers/vmlinux-6.18.15-186"}}
                """)
            }
        )

        let properties = try await service.systemProperties(timeout: 2)

        #expect(properties.kernelBinaryPath == "opt/kata/share/kata-containers/vmlinux-6.18.15-186")
        #expect(await recorder.calls() == [
            .init(path: "/supported/container", arguments: ["system", "property", "list", "--format", "json"], timeout: 2, label: "app"),
        ])
    }

    @Test func systemPropertiesRejectsMissingConfiguredKernel() async {
        let service = ContainerService(
            containerPath: "/supported/container",
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                runtimeSuccess(stdout: "{\"kernel\":{\"binaryPath\":\"\"}}")
            }
        )

        await #expect(throws: ContainerSystemPropertiesError.invalidResponse(
            output: "{\"kernel\":{\"binaryPath\":\"\"}}"
        )) {
            _ = try await service.systemProperties()
        }
    }
}

private struct RuntimeCall: Sendable, Equatable {
    let path: String
    let arguments: [String]
    let timeout: TimeInterval
    let label: String
}

private actor RuntimeCallRecorder {
    private var recordedCalls: [RuntimeCall] = []

    func record(executableURL: URL, arguments: [String], timeout: TimeInterval, label: String) {
        recordedCalls.append(.init(path: executableURL.path, arguments: arguments, timeout: timeout, label: label))
    }

    func calls() -> [RuntimeCall] {
        recordedCalls
    }
}

private func runtimeSuccess(stdout: String = "") -> ProcessRunner.ProcessResult {
    ProcessRunner.ProcessResult(stdout: stdout, stderr: "", exitCode: 0, terminationReason: .exit)
}

private func runtimeFailure(stderr: String) -> ProcessRunner.ProcessResult {
    ProcessRunner.ProcessResult(stdout: "", stderr: stderr, exitCode: 1, terminationReason: .exit)
}
