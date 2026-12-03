import Foundation
import Testing
@testable import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite("System prerequisite checks")
@MainActor
struct SystemPrerequisiteCheckerTests {
    @Test("reports a runtime resolution failure without probing the service")
    func runtimeResolutionFailureSkipsServiceProbe() async {
        let recorder = InvocationRecorder()
        let checker = makeChecker(
            recorder: recorder,
            isRuntimeExecutable: { _ in false }
        ) { _ in
            return failure(stderr: "the process should not run")
        }

        await checker.checkAll()

        #expect(checker.state.containerRuntime == .failed(.runtimeNotFound))
        #expect(checker.state.containerService == .warning(.runtimeUnavailable))
        #expect(checker.state.linuxKernel == .warning(.runtimeUnavailable))
        #expect(checker.state.runtimePath == nil)
        #expect(checker.state.runtimeVersion == nil)
        #expect(!checker.state.allMet)
        #expect(await recorder.arguments().isEmpty)
    }

    @Test("rejects runtime versions below 1.7.0 without probing the service")
    func unsupportedRuntimeVersionSkipsServiceProbe() async {
        let recorder = InvocationRecorder()
        let checker = makeChecker(recorder: recorder) { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.6.1\n")
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()

        #expect(checker.state.containerRuntime == .failed(.runtimeUnsupported))
        #expect(checker.state.containerService == .warning(.runtimeUnavailable))
        #expect(checker.state.linuxKernel == .warning(.runtimeUnavailable))
        #expect(checker.state.runtimePath == "/bin/sh")
        #expect(checker.state.runtimeVersion == .init(major: 1, minor: 6, patch: 1))
        #expect(checker.state.unsupportedRuntime?.installedVersion == .init(major: 1, minor: 6, patch: 1))
        #expect(checker.state.lastCheckedAt != nil)
        #expect(!checker.state.allMet)
        #expect(await recorder.arguments() == [["--version"]])

        await checker.pollLiveness()
        #expect(await recorder.arguments() == [["--version"]])
    }

    @Test("checkAll syncs ContainerService containerPath before probing the control plane")
    func checkAllSyncsContainerServicePathBeforeProbing() async {
        let recorder = InvocationRecorder()
        let executor = ProcessExecutor { executableURL, arguments, _, _, _ in
            await recorder.record(arguments)
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1\n")
            case ["ls", "--all", "--format", "json"]:
                #expect(executableURL.path == "/usr/local/bin/container")
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                #expect(executableURL.path == "/usr/local/bin/container")
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                #expect(executableURL.path == "/usr/local/bin/container")
                return success(stdout: runningSystemStatusJSON())
            default:
                return failure(stderr: "unexpected command")
            }
        }
        let runtimeResolver = ContainerRuntimeResolver(
            candidatePaths: ["/opt/homebrew/bin/container", "/usr/local/bin/container"],
            isExecutable: { $0 == "/usr/local/bin/container" },
            resolveSymlinks: { $0 },
            processExecutor: executor
        )
        let containerService = ContainerService(
            containerPath: "/opt/homebrew/bin/container",
            processExecutor: executor
        )
        let checker = SystemPrerequisiteChecker(
            runtimeResolver: runtimeResolver,
            systemChecker: SystemServiceChecker(
                containerService: containerService,
                defaultKernelInspector: { _ in .configured(location: URL(fileURLWithPath: "/tmp/vmlinux")) }
            ),
            releaseChecker: ContainerRuntimeReleaseChecker { _ in (Data(), 500) }
        )

        await checker.checkAll()

        #expect(containerService.containerPath == "/usr/local/bin/container")
        #expect(checker.state.runtimePath == "/usr/local/bin/container")
        #expect(checker.state.runtimeVersion == .init(major: 1, minor: 7, patch: 1))
        #expect(checker.state.kernelLocation == URL(fileURLWithPath: "/tmp/vmlinux"))
        #expect(checker.state.serviceVersionSkew == nil)
        #expect(checker.state.allMet)
        #expect(await recorder.arguments() == [
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["system", "status", "--format", "json"],
        ])
    }

    @Test("checkRuntimeUpdate updates state and clears when baseline version changes")
    func checkRuntimeUpdatePublishesAndResetsAcrossUpgrades() async throws {
        let releaseJSON = """
        {
          "tag_name": "v1.7.1",
          "html_url": "https://github.com/apple/container/releases/tag/1.7.1",
          "assets": [
            {
              "name": "container-installer-signed.pkg",
              "browser_download_url": "https://github.com/apple/container/releases/download/1.7.1/container-installer-signed.pkg"
            }
          ]
        }
        """
        let versionBox = RuntimeVersionBox("1.7.0")
        let checker = makeChecker(
            releaseChecker: ContainerRuntimeReleaseChecker { _ in
                (Data(releaseJSON.utf8), 200)
            }
        ) { arguments in
            let current = await versionBox.current()
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version \(current)\n")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"\(current)\"},\"server\":{\"version\":\"\(current)\"}}")
            case ["system", "status", "--format", "json"]:
                return success(stdout: runningSystemStatusJSON())
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()
        await checker.checkRuntimeUpdate()

        let expectedPage = try #require(URL(string: "https://github.com/apple/container/releases/tag/1.7.1"))
        let expectedInstaller = try #require(URL(string: "https://github.com/apple/container/releases/download/1.7.1/container-installer-signed.pkg"))
        #expect(checker.state.runtimeUpdateState == .updateAvailable(ContainerRuntimeReleaseInfo(
            version: ContainerRuntimeVersion(major: 1, minor: 7, patch: 1),
            releasePageURL: expectedPage,
            signedInstallerURL: expectedInstaller
        )))

        await versionBox.set("1.7.1")
        await checker.checkAll()
        #expect(checker.state.runtimeUpdateState == .idle)

        await checker.checkRuntimeUpdate()
        #expect(checker.state.runtimeUpdateState == .upToDate(ContainerRuntimeReleaseInfo(
            version: ContainerRuntimeVersion(major: 1, minor: 7, patch: 1),
            releasePageURL: expectedPage,
            signedInstallerURL: expectedInstaller
        )))

        let offlineChecker = makeChecker(
            releaseChecker: ContainerRuntimeReleaseChecker { _ in
                throw URLError(.notConnectedToInternet)
            }
        ) { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1\n")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                return success(stdout: runningSystemStatusJSON())
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await offlineChecker.checkAll()
        await offlineChecker.checkRuntimeUpdate()
        #expect(offlineChecker.state.runtimeUpdateState == .unavailable)
    }

    @Test("reports control-plane version skew with both versions")
    func reportsControlPlaneVersionSkew() async {
        let checker = makeChecker { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.0\"}}")
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()

        #expect(checker.state.containerService.isBlocking)
        #expect(checker.state.serviceVersionSkew == .init(
            clientVersion: .init(major: 1, minor: 7, patch: 1),
            serverVersion: .init(major: 1, minor: 7, patch: 0)
        ))
        #expect(checker.state.linuxKernel == .warning(.kernelWaitingForVersionMatch))
    }

    @Test(arguments: [false, true])
    func blocksOnlyKernelDependentWorkWhenTheKernelIsUnavailable(needsConfiguration: Bool) async throws {
        let checker = makeChecker(
            kernelInspector: { _ in
                if needsConfiguration {
                    return .configurationRequired(diagnostic: "The default Linux kernel is not configured.")
                }
                return .unavailable(diagnostic: "The default Linux kernel could not be inspected.")
            }
        ) { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                return success(stdout: runningSystemStatusJSON())
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()

        #expect(checker.state.linuxKernel == .failed(needsConfiguration ? .kernelConfigurationRequired : .kernelUnavailable))
        #expect(checker.state.kernelLocation == nil)
        await #expect(throws: WorkspaceLifecyclePreflightError.runtimeNotReady) {
            try await checker.requireLiveRuntime()
        }
        try await checker.requireLiveRuntime(requiresKernel: false)
    }

    @Test("configures a kernel requirement reported by a Workspace operation and re-probes afterward")
    func configuresKnownKernelRecoveryAndReprobes() async {
        let recorder = InvocationRecorder()
        let script = KernelRecoveryScript()
        let checker = makeChecker(recorder: recorder) { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        checker.recordKernelRequirement(.kernelConfigurationRequired(
            reason: "default kernel not configured for architecture arm64"
        ))

        #expect(checker.state.linuxKernel == .failed(.kernelConfigurationRequired))

        await checker.configureKernel()

        #expect(checker.state.linuxKernel == .met)
        #expect(checker.state.containerService == .met)
        #expect(!checker.state.isConfiguringKernel)
        #expect(await recorder.arguments() == [
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["system", "status", "--format", "json"],
            ["system", "kernel", "set", "--recommended", "--arch", "arm64", "--force"],
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["system", "status", "--format", "json"],
        ])
    }

    @Test(arguments: ["vmlinux", "vmlinux-recommended"])
    func comparesTheKernelRecommendationWithoutMutation(recommendedKernel: String) async {
        let recorder = InvocationRecorder()
        let checker = makeChecker(recorder: recorder) { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                return success(stdout: runningSystemStatusJSON())
            case ["system", "property", "list", "--format", "json"]:
                return success(stdout: "{\"kernel\":{\"binaryPath\":\"opt/kata/\(recommendedKernel)\"}}")
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()
        let baselineCount = await recorder.arguments().count
        let result = await checker.checkRecommendedKernel()

        #expect(result == (recommendedKernel == "vmlinux" ? .matches : .different))
        #expect(checker.state.allMet)
        #expect(!checker.state.isCheckingRecommendedKernel)
        #expect(Array(await recorder.arguments().dropFirst(baselineCount)) == [
            ["system", "status", "--format", "json"],
            ["system", "property", "list", "--format", "json"],
        ])
    }

    @Test("updates a configured kernel and re-probes afterward")
    func updatesConfiguredKernelAndReprobes() async {
        let recorder = InvocationRecorder()
        let script = KernelRecoveryScript()
        let checker = makeChecker(recorder: recorder) { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()

        #expect(await checker.updateKernel())
        #expect(checker.state.linuxKernel == .met)
        #expect(!checker.state.isConfiguringKernel)
        #expect(await recorder.arguments() == [
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["system", "status", "--format", "json"],
            ["system", "kernel", "set", "--recommended", "--arch", "arm64", "--force"],
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["system", "status", "--format", "json"],
        ])
    }

    @Test("admits one System operation at a time")
    func admitsOneSystemOperationAtATime() async {
        let recorder = InvocationRecorder()
        let gate = SystemOperationGate()
        let checker = makeChecker(recorder: recorder) { arguments in
            switch arguments {
            case ["--version"]:
                await gate.enterAndWait()
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                return success(stdout: runningSystemStatusJSON())
            default:
                return failure(stderr: "unexpected command")
            }
        }

        async let systemCheck: Void = checker.checkAll()
        await gate.waitForEntry()

        #expect(checker.state.isPerformingSystemOperation)
        #expect(await checker.checkRecommendedKernel() == nil)
        #expect(await recorder.arguments() == [["--version"]])

        await gate.release()
        await systemCheck

        #expect(!checker.state.isPerformingSystemOperation)
        #expect(checker.state.allMet)
    }

    @Test("starts the service and refreshes the control-plane details")
    func startsServiceThenReprobes() async {
        let recorder = InvocationRecorder()
        let script = ServiceStartScript()
        let checker = makeChecker(recorder: recorder) { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        let stoppedReport = checker.state.completedCheckID
        #expect(checker.state.containerService == .failed(.serviceUnavailable))
        #expect(checker.state.linuxKernel == .warning(.kernelWaitingForService))
        await checker.startService()

        #expect(checker.state.containerService == .met)
        #expect(checker.state.completedCheckID != stoppedReport)
        #expect(!checker.state.isStartingService)
        #expect(await recorder.arguments() == [
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "start", "--disable-kernel-install"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["--version"],
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
            ["system", "status", "--format", "json"],
        ])
    }

    @Test("keeps container version failures out of prerequisite state")
    func keepsContainerVersionFailuresOutOfPrerequisiteState() async {
        let untrustedDetail = "UNTRUSTED-VERSION-DETAIL"
        let checker = makeChecker { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return failure(stderr: untrustedDetail)
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()

        #expect(checker.state.containerService == .warning(.serviceVersionUnavailable))
        #expect(checker.state.linuxKernel == .warning(.kernelWaitingForVersionVerification))
        #expect(!checker.state.allMet)
        #expect(!SystemPrerequisiteDiagnostic.serviceVersionUnavailable.message.contains(untrustedDetail))
    }

    @Test("keeps service start failures out of prerequisite state")
    func keepsServiceStartFailuresOutOfPrerequisiteState() async {
        let untrustedDetail = "UNTRUSTED-START-DETAIL"
        let checker = makeChecker { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return failure(stderr: "service is not running")
            case ["system", "start", "--disable-kernel-install"]:
                return failure(stderr: untrustedDetail)
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()
        await checker.startService()

        #expect(checker.state.containerService == .failed(.serviceStartFailed))
        #expect(!checker.state.isStartingService)
        #expect(!SystemPrerequisiteDiagnostic.serviceStartFailed.message.contains(untrustedDetail))
    }

    @Test("keeps runtime and kernel probe failures out of prerequisite state")
    func keepsRuntimeAndKernelProbeFailuresOutOfPrerequisiteState() async {
        let runtimeDetail = "UNTRUSTED-RUNTIME-DETAIL"
        let kernelDetail = "UNTRUSTED-KERNEL-DETAIL"
        let runtimeChecker = makeChecker { arguments in
            switch arguments {
            case ["--version"]:
                return failure(stderr: runtimeDetail)
            default:
                return failure(stderr: "unexpected command")
            }
        }
        let kernelChecker = makeChecker { arguments in
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                return .init(
                    stdout: runningSystemStatusJSON(),
                    stderr: kernelDetail,
                    exitCode: 1,
                    terminationReason: .exit
                )
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await runtimeChecker.checkAll()
        await kernelChecker.checkAll()

        #expect(runtimeChecker.state.containerRuntime == .warning(.runtimeUnavailable))
        #expect(runtimeChecker.state.containerService == .warning(.runtimeUnavailable))
        #expect(!runtimeChecker.state.allMet)
        #expect(kernelChecker.state.linuxKernel == .failed(.kernelUnavailable))
        #expect(!SystemPrerequisiteDiagnostic.runtimeUnavailable.message.contains(runtimeDetail))
        #expect(!SystemPrerequisiteDiagnostic.kernelUnavailable.message.contains(kernelDetail))
    }

    @Test("a liveness failure retains the last baseline details and revokes readiness")
    func livenessFailureRetainsBaselineDetails() async {
        let script = LivenessScript()
        let checker = makeChecker { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        let runtimePath = checker.state.runtimePath
        let runtimeVersion = checker.state.runtimeVersion

        await script.stopService()
        await checker.pollLiveness()

        #expect(checker.state.containerRuntime == .met)
        #expect(checker.state.runtimePath == runtimePath)
        #expect(checker.state.runtimeVersion == runtimeVersion)
        #expect(checker.state.containerService == .failed(.serviceUnavailable))
        #expect(checker.state.linuxKernel == .warning(.kernelWaitingForService))
        #expect(!checker.state.allMet)
    }

    @Test("a full baseline rebases liveness before the next service failure")
    func fullBaselineRebasesLivenessBeforeNextServiceFailure() async {
        let script = LivenessScript()
        let checker = makeChecker { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        await script.stopService()
        await checker.pollLiveness()
        #expect(!checker.state.allMet)

        await script.startService()
        await checker.checkAll()
        #expect(checker.state.allMet)

        await script.stopService()
        await checker.pollLiveness()
        #expect(checker.state.containerService == .failed(.serviceUnavailable))
        #expect(!checker.state.allMet)
    }

    @Test("repeated liveness failures do not refresh the System report", arguments: [false, true])
    func repeatedLivenessFailuresDoNotRefreshSystemReport(versionMismatch: Bool) async {
        let recorder = InvocationRecorder()
        let script = LivenessScript()
        let checker = makeChecker(recorder: recorder) { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        let completedCheckID = checker.state.completedCheckID
        let baselineCount = await recorder.arguments().count
        let list = ["ls", "--all", "--format", "json"]
        let version = ["system", "version", "--format", "json"]
        let expectedProbes: [[String]]
        if versionMismatch {
            await script.setVersionMismatch()
            expectedProbes = [list, version, list, version]
        } else {
            await script.stopService()
            expectedProbes = [list, list]
        }

        await checker.pollLiveness()
        await checker.pollLiveness()

        #expect(checker.state.containerService == .failed(versionMismatch ? .serviceVersionMismatch : .serviceUnavailable))
        #expect(checker.state.completedCheckID == completedCheckID)
        #expect(Array(await recorder.arguments().dropFirst(baselineCount)) == expectedProbes)
    }

    @Test("liveness recovery refreshes once before later healthy polls")
    func livenessRecoveryRefreshesOnceBeforeLaterHealthyPolls() async {
        let recorder = InvocationRecorder()
        let script = LivenessScript()
        let checker = makeChecker(recorder: recorder) { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        await script.stopService()
        await checker.pollLiveness()
        await script.startService()
        await checker.pollLiveness()
        let argumentsAfterRecovery = await recorder.arguments()
        await checker.pollLiveness()

        #expect(checker.state.allMet)
        #expect((await recorder.arguments()).count == argumentsAfterRecovery.count + 2)
        #expect((await recorder.arguments()).suffix(2) == [
            ["ls", "--all", "--format", "json"],
            ["system", "version", "--format", "json"],
        ])
    }

    @Test("action admission rechecks a previously healthy control plane")
    func actionAdmissionRechecksControlPlane() async {
        let script = LivenessScript()
        let checker = makeChecker { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()
        await script.stopService()

        do {
            try await checker.requireLiveRuntime()
            Issue.record("Expected runtime preflight to reject the stopped service")
        } catch is WorkspaceLifecyclePreflightError {
            #expect(checker.state.containerService == .failed(.serviceUnavailable))
        } catch {
            Issue.record("Expected runtime preflight, got \(error.localizedDescription)")
        }
    }

    @Test("a full refresh keeps the completed System report visible while validation runs")
    func fullRefreshKeepsCompletedReportVisible() async {
        let gate = RefreshGate()
        let checker = makeChecker { arguments in
            if arguments == ["--version"] {
                await gate.waitIfArmed()
            }
            switch arguments {
            case ["--version"]:
                return success(stdout: "container version 1.7.1")
            case ["ls", "--all", "--format", "json"]:
                return success(stdout: "[]")
            case ["system", "version", "--format", "json"]:
                return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
            case ["system", "status", "--format", "json"]:
                return success(stdout: runningSystemStatusJSON())
            default:
                return failure(stderr: "unexpected command")
            }
        }

        await checker.checkAll()
        let runtimePath = checker.state.runtimePath
        let kernelLocation = checker.state.kernelLocation

        await gate.arm()
        async let refresh: Void = checker.checkAll()
        await gate.waitForEntry()

        #expect(checker.state.allMet)
        #expect(!checker.state.isChecking)
        #expect(checker.state.runtimePath == runtimePath)
        #expect(checker.state.kernelLocation == kernelLocation)

        await gate.release()
        await refresh
        #expect(checker.state.allMet)
    }

    @Test("a stale liveness failure cannot replace a newer baseline report")
    func staleLivenessFailureCannotReplaceNewerBaseline() async {
        let script = StaleLivenessScript()
        let checker = makeChecker { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()

        async let poll: Void = checker.pollLiveness()
        await script.waitForLivenessEntry()
        await checker.checkAll()
        await script.releaseLiveness()
        await poll

        #expect(checker.state.containerRuntime == .met)
        #expect(checker.state.containerService == .met)
        #expect(checker.state.linuxKernel == .met)
        #expect(checker.state.allMet)
    }

    @Test("overlapping liveness polls use one control-plane probe")
    func overlappingLivenessPollsUseOneControlPlaneProbe() async {
        let script = CoalescedLivenessScript()
        let checker = makeChecker { arguments in
            await script.response(for: arguments)
        }

        await checker.checkAll()

        async let firstPoll: Void = checker.pollLiveness()
        await script.waitForLivenessEntry()
        await checker.pollLiveness()
        let countBeforeRelease = await script.listInvocationCount()
        #expect(countBeforeRelease == 2)

        await script.releaseLiveness()
        await firstPoll
        let countAfterRelease = await script.listInvocationCount()
        #expect(countAfterRelease == 2)
    }

    private func makeChecker(
        recorder: InvocationRecorder = .init(),
        isRuntimeExecutable: @escaping ContainerRuntimeResolver.IsExecutable = { $0 == "/bin/sh" },
        kernelInspector: @escaping SystemServiceChecker.DefaultKernelInspector = { _ in
            .configured(location: URL(fileURLWithPath: "/tmp/vmlinux"))
        },
        releaseChecker: ContainerRuntimeReleaseChecker = ContainerRuntimeReleaseChecker { _ in (Data(), 500) },
        response: @escaping @Sendable ([String]) async -> ProcessRunner.ProcessResult
    ) -> SystemPrerequisiteChecker {
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            await recorder.record(arguments)
            return await response(arguments)
        }
        let runtimeResolver = ContainerRuntimeResolver(
            candidatePaths: ["/bin/sh"],
            isExecutable: isRuntimeExecutable,
            processExecutor: executor
        )
        let containerService = ContainerService(
            containerPath: "/bin/sh",
            processExecutor: executor
        )
        return SystemPrerequisiteChecker(
            runtimeResolver: runtimeResolver,
            systemChecker: SystemServiceChecker(
                containerService: containerService,
                defaultKernelInspector: kernelInspector
            ),
            releaseChecker: releaseChecker
        )
    }
}

private actor InvocationRecorder {
    private var recordedArguments: [[String]] = []

    func record(_ arguments: [String]) {
        recordedArguments.append(arguments)
    }

    func arguments() -> [[String]] {
        recordedArguments
    }
}

private actor RuntimeVersionBox {
    private var value: String

    init(_ value: String) {
        self.value = value
    }

    func current() -> String {
        value
    }

    func set(_ value: String) {
        self.value = value
    }
}

private actor SystemOperationGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitForEntry() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor KernelRecoveryScript {
    func response(for arguments: [String]) -> ProcessRunner.ProcessResult {
        switch arguments {
        case ["--version"]:
            return success(stdout: "container version 1.7.1")
        case ["ls", "--all", "--format", "json"]:
            return success(stdout: "[]")
        case ["system", "version", "--format", "json"]:
            return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
        case ["system", "status", "--format", "json"]:
            return success(stdout: runningSystemStatusJSON())
        case ["system", "kernel", "set", "--recommended", "--arch", "arm64", "--force"]:
            return success()
        default:
            return failure(stderr: "unexpected command")
        }
    }
}

private actor ServiceStartScript {
    private var started = false

    func response(for arguments: [String]) -> ProcessRunner.ProcessResult {
        switch arguments {
        case ["--version"]:
            return success(stdout: "container version 1.7.1")
        case ["ls", "--all", "--format", "json"] where !started:
            return failure(stderr: "service is not running")
        case ["system", "start", "--disable-kernel-install"]:
            started = true
            return success()
        case ["ls", "--all", "--format", "json"]:
            return success(stdout: "[]")
        case ["system", "version", "--format", "json"]:
            return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
        case ["system", "status", "--format", "json"]:
            return success(stdout: runningSystemStatusJSON())
        default:
            return failure(stderr: "unexpected command")
        }
    }
}

private actor LivenessScript {
    private var serviceRunning = true
    private var serverVersion = "1.7.1"

    func stopService() {
        serviceRunning = false
    }

    func startService() {
        serviceRunning = true
    }

    func setVersionMismatch() {
        serverVersion = "1.7.0"
    }

    func response(for arguments: [String]) -> ProcessRunner.ProcessResult {
        switch arguments {
        case ["--version"]:
            return success(stdout: "container version 1.7.1")
        case ["ls", "--all", "--format", "json"] where serviceRunning:
            return success(stdout: "[]")
        case ["ls", "--all", "--format", "json"]:
            return failure(stderr: "service is not running")
        case ["system", "version", "--format", "json"]:
            return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"\(serverVersion)\"}}")
        case ["system", "status", "--format", "json"]:
            return success(stdout: runningSystemStatusJSON())
        default:
            return failure(stderr: "unexpected command")
        }
    }
}

private actor StaleLivenessScript {
    private let gate = SystemOperationGate()
    private var listInvocationCount = 0

    func waitForLivenessEntry() async {
        await gate.waitForEntry()
    }

    func releaseLiveness() async {
        await gate.release()
    }

    func response(for arguments: [String]) async -> ProcessRunner.ProcessResult {
        switch arguments {
        case ["--version"]:
            return success(stdout: "container version 1.7.1")
        case ["ls", "--all", "--format", "json"]:
            listInvocationCount += 1
            if listInvocationCount == 2 {
                await gate.enterAndWait()
                return failure(stderr: "service is not running")
            }
            return success(stdout: "[]")
        case ["system", "version", "--format", "json"]:
            return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
        case ["system", "status", "--format", "json"]:
            return success(stdout: runningSystemStatusJSON())
        default:
            return failure(stderr: "unexpected command")
        }
    }
}

private actor CoalescedLivenessScript {
    private let gate = SystemOperationGate()
    private var listInvocationCountValue = 0

    func waitForLivenessEntry() async {
        await gate.waitForEntry()
    }

    func releaseLiveness() async {
        await gate.release()
    }

    func listInvocationCount() -> Int {
        listInvocationCountValue
    }

    func response(for arguments: [String]) async -> ProcessRunner.ProcessResult {
        switch arguments {
        case ["--version"]:
            return success(stdout: "container version 1.7.1")
        case ["ls", "--all", "--format", "json"]:
            listInvocationCountValue += 1
            if listInvocationCountValue == 2 {
                await gate.enterAndWait()
            }
            return success(stdout: "[]")
        case ["system", "version", "--format", "json"]:
            return success(stdout: "{\"client\":{\"version\":\"1.7.1\"},\"server\":{\"version\":\"1.7.1\"}}")
        case ["system", "status", "--format", "json"]:
            return success(stdout: runningSystemStatusJSON())
        default:
            return failure(stderr: "unexpected command")
        }
    }
}

private actor RefreshGate {
    private var armed = false
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func arm() {
        armed = true
    }

    func waitIfArmed() async {
        guard armed else { return }
        armed = false
        entered = true
        let waiters = entryWaiters
        entryWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitForEntry() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private nonisolated func success(stdout: String = "") -> ProcessRunner.ProcessResult {
    .init(stdout: stdout, stderr: "", exitCode: 0, terminationReason: .exit)
}

private nonisolated func failure(stderr: String) -> ProcessRunner.ProcessResult {
    .init(stdout: "", stderr: stderr, exitCode: 1, terminationReason: .exit)
}

private nonisolated func runningSystemStatusJSON() -> String {
    """
    {
      "client": { "version": "1.7.1" },
      "host": { "architecture": "arm64" },
      "paths": { "appRoot": "/tmp/container-root", "installRoot": "/usr/local/" },
      "resources": { "containersTotal": 0 },
      "server": { "version": "1.7.1" },
      "status": "running"
    }
    """
}
