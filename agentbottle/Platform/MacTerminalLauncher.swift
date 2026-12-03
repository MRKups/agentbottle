import AgentBottleContracts
import AgentBottleRuntime
import AppKit
import Darwin
import Foundation
import OSLog

@MainActor
enum MacTerminalDetector {
    static func applicationURL(
        for type: TerminalType,
        resolver: ((String) -> URL?)? = nil
    ) -> URL? {
        let resolve = resolver ?? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        for bundleID in type.bundleIdentifiers {
            if let url = resolve(bundleID) {
                return url
            }
        }
        if type == .terminal {
            let systemURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            if FileManager.default.fileExists(atPath: systemURL.path) {
                return systemURL
            }
        }
        return nil
    }

    static func isInstalled(
        _ type: TerminalType,
        resolver: ((String) -> URL?)? = nil
    ) -> Bool {
        type.isBuiltIn || applicationURL(for: type, resolver: resolver) != nil
    }

    static func installedTerminals(
        resolver: ((String) -> URL?)? = nil
    ) -> Set<TerminalType> {
        Set(TerminalType.allCases.filter { isInstalled($0, resolver: resolver) })
    }

    static func runningApplications(for type: TerminalType) -> [NSRunningApplication] {
        type.bundleIdentifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
    }
}

@MainActor
final class MacTerminalLauncher {
    enum Outcome {
        case attached
        case copiedCommand
    }
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "MacTerminalLauncher")
    private let runtime: any ContainerRuntimePort
    private let helperPath: String
    private let sessionStore = TerminalSessionArtifactStore()

    init(runtime: any ContainerRuntimePort, helperPath: String) {
        self.runtime = runtime
        self.helperPath = helperPath
    }

    func launchTerminal(
        for workspace: Workspace,
        agentCommand: [String],
        terminalType: TerminalType,
        identity: ContainerInstanceIdentity
    ) async throws -> Outcome {
        let containerName = workspace.containerName
        logger.info("[action] \(containerName): ladder launch (\(terminalType.displayName))")

        let session = try makeSession(identity: identity, command: agentCommand)
        let sessionFileURL = try await sessionStore.write(session)

        for rung in TerminalLaunchPlan.rungs(for: terminalType) {
            try Task.checkCancellation()
            let didDispatch: Bool
            switch rung {
            case .native:
                guard MacTerminalDetector.isInstalled(terminalType) else { continue }
                do {
                    didDispatch = try await launchNativeTerminal(
                        containerName: containerName,
                        terminalType: terminalType,
                        sessionFileURL: sessionFileURL
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logger.warning("[cli] \(containerName): rung 1 failed: \(error.localizedDescription)")
                    continue
                }
            case .terminalAppFloor:
                didDispatch = await launchTerminalAppFloor(containerName: containerName, sessionFileURL: sessionFileURL)
            case .clipboard:
                try copySessionCommand(sessionFileURL: sessionFileURL)
                DesktopEffects.live.presentSheetAlert(
                    "Terminal Session Not Confirmed",
                    "A connect command for “\(workspace.name)” was copied. If the session did not open, paste it into your terminal.",
                    "OK", nil, nil
                )
                return .copiedCommand
            }
            if didDispatch, try await confirmAttachment(session) {
                logger.info("[action] \(containerName): terminal session attached")
                return .attached
            }
        }
        throw TerminalLauncherError.sessionNotConfirmed
    }

    func copyConnectCommand(for workspace: Workspace) async throws {
        let containers = try await runtime.list(timeout: ContainerReadinessProbes.readinessProbeTimeout)
        guard let container = containers.first(where: { $0.belongs(to: workspace) && $0.state == .running }) else {
            throw TerminalLauncherError.workspaceNotRunning
        }
        let session = try makeSession(identity: container.identity, command: WorkspaceShell.loginArguments)
        let url = try await sessionStore.write(session)
        try copySessionCommand(sessionFileURL: url)
    }

    private func makeSession(identity: ContainerInstanceIdentity, command: [String]) throws -> TerminalSession {
        try TerminalSession(
            containerIdentity: identity,
            runtimePath: runtime.containerPath,
            sessionId: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            command: command
        )
    }

    private func confirmAttachment(_ session: TerminalSession) async throws -> Bool {
        do {
            guard try await runtime.waitForSessionMarker(name: session.containerName, sessionID: session.sessionId) else {
                return false
            }
            let containers = try await runtime.list(timeout: 3)
            return containers.contains { $0.identity == session.containerIdentity && $0.state == .running }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("[cli] \(session.containerName): attachment could not be confirmed: \(error.localizedDescription)")
            return false
        }
    }

    private func launchNativeTerminal(
        containerName: String,
        terminalType: TerminalType,
        sessionFileURL: URL
    ) async throws -> Bool {
        switch terminalType {
        case .ghostty, .iterm2, .rex:
            return try await launchAppleScriptTerminal(
                containerName: containerName,
                terminalType: terminalType,
                sessionFileURL: sessionFileURL
            )
        case .alacritty:
            return try await launchAlacritty(containerName: containerName, sessionFileURL: sessionFileURL)
        case .kitty:
            return try await launchKitty(containerName: containerName, sessionFileURL: sessionFileURL)
        case .wezterm:
            return try await launchWezTerm(containerName: containerName, sessionFileURL: sessionFileURL)
        case .terminal:
            return false
        }
    }

    private func launchAppleScriptTerminal(
        containerName: String,
        terminalType: TerminalType,
        sessionFileURL: URL
    ) async throws -> Bool {
        guard let source = TerminalLaunchPlan.appleScriptSource(
            for: terminalType,
            executable: helperPath,
            arguments: TerminalLaunchPlan.helperArguments(sessionFilePath: sessionFileURL.path)
        ) else {
            return false
        }

        logger.info("[cli] \(containerName): osascript \(terminalType.displayName) launch")
        let result = try await ProcessRunner.runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
            arguments: ["-e", source],
            timeout: 30,
            label: containerName
        )
        if result.timedOut { return true } // A timed-out Apple Event may still have opened a window.
        guard result.terminationReason == .exit, result.exitCode == 0 else {
            logger.error("[cli] \(containerName): osascript failed: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            throw TerminalLauncherError.appleScriptFailed
        }
        logger.info("[cli] \(containerName): terminal request accepted via osascript (\(terminalType.displayName))")
        return true
    }

    private func launchAlacritty(containerName: String, sessionFileURL: URL) async throws -> Bool {
        guard let appURL = MacTerminalDetector.applicationURL(for: .alacritty) else {
            return false
        }
        let helperArgs = TerminalLaunchPlan.helperArguments(sessionFilePath: sessionFileURL.path)
        let runningApps = MacTerminalDetector.runningApplications(for: .alacritty)

        if !runningApps.isEmpty {
            let binaryURL = appURL.appendingPathComponent("Contents/MacOS/alacritty")
            let arguments = TerminalLaunchPlan.alacrittyIPCArguments(executable: helperPath, arguments: helperArgs)
            logger.info("[cli] \(containerName): launching Alacritty window via IPC")
            let result = try await ProcessRunner.runProcess(
                executableURL: binaryURL,
                arguments: arguments,
                timeout: 5,
                label: containerName
            )
            if result.timedOut { return true }
            if result.terminationReason == .exit, result.exitCode == 0 {
                _ = runningApps.first?.activate()
                logger.info("[cli] \(containerName): launched Alacritty window via IPC")
                return true
            }
            logger.warning("[cli] \(containerName): alacritty IPC failed, launching directly: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        config.arguments = TerminalLaunchPlan.alacrittyDirectArguments(executable: helperPath, arguments: helperArgs)
        logger.info("[cli] \(containerName): launching Alacritty directly")
        requestApplication(at: appURL, configuration: config, containerName: containerName)
        return true
    }

    private func launchKitty(containerName: String, sessionFileURL: URL) async throws -> Bool {
        guard let appURL = MacTerminalDetector.applicationURL(for: .kitty) else {
            return false
        }
        let helperArgs = TerminalLaunchPlan.helperArguments(sessionFilePath: sessionFileURL.path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        config.arguments = TerminalLaunchPlan.kittyDirectArguments(executable: helperPath, arguments: helperArgs)
        logger.info("[cli] \(containerName): launching Kitty directly")
        requestApplication(at: appURL, configuration: config, containerName: containerName)
        return true
    }

    private func launchWezTerm(containerName: String, sessionFileURL: URL) async throws -> Bool {
        guard let appURL = MacTerminalDetector.applicationURL(for: .wezterm) else {
            return false
        }
        let helperArgs = TerminalLaunchPlan.helperArguments(sessionFilePath: sessionFileURL.path)
        let runningApps = MacTerminalDetector.runningApplications(for: .wezterm)

        if !runningApps.isEmpty {
            let binaryURL = appURL.appendingPathComponent("Contents/MacOS/wezterm")
            let arguments = TerminalLaunchPlan.weztermIPCArguments(executable: helperPath, arguments: helperArgs)
            logger.info("[cli] \(containerName): launching WezTerm window via CLI")
            let result = try await ProcessRunner.runProcess(
                executableURL: binaryURL,
                arguments: arguments,
                timeout: 10,
                label: containerName
            )
            if result.timedOut { return true }
            if result.terminationReason == .exit, result.exitCode == 0 {
                _ = runningApps.first?.activate()
                logger.info("[cli] \(containerName): launched WezTerm window via CLI")
                return true
            }
            logger.warning("[cli] \(containerName): wezterm CLI spawn failed, launching directly: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = !runningApps.isEmpty
        config.arguments = TerminalLaunchPlan.weztermDirectArguments(executable: helperPath, arguments: helperArgs)
        logger.info("[cli] \(containerName): launching WezTerm directly")
        requestApplication(at: appURL, configuration: config, containerName: containerName)
        return true
    }

    private func requestApplication(at url: URL, configuration: NSWorkspace.OpenConfiguration, containerName: String) {
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [logger] _, error in
            if let error {
                logger.warning("[cli] \(containerName): terminal request failed: \(error.localizedDescription)")
            }
        }
    }

    private func launchTerminalAppFloor(
        containerName: String,
        sessionFileURL: URL
    ) async -> Bool {
        guard let terminalAppURL = MacTerminalDetector.applicationURL(for: .terminal) else {
            logger.error("[action] \(containerName): Terminal.app bundle not found")
            return false
        }

        let scriptURL: URL
        do {
            scriptURL = try await sessionStore.writeFloorScript(helperPath: helperPath, sessionFileURL: sessionFileURL)
        } catch {
            logger.error("[io] \(containerName): floor script write failed: \(error.localizedDescription)")
            return false
        }
        logger.info("[io] \(containerName): wrote floor script")

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        logger.info("[cli] \(containerName): launching floor (Terminal.app)")
        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalAppURL, configuration: config) { [logger] _, error in
            if let error {
                logger.warning("[cli] \(containerName): Terminal.app request failed: \(error.localizedDescription)")
            }
        }
        return true
    }

    private func copySessionCommand(sessionFileURL: URL) throws {
        let command = TerminalLaunchPlan.shellCommand(
            executable: helperPath,
            arguments: TerminalLaunchPlan.helperArguments(sessionFilePath: sessionFileURL.path)
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(command, forType: .string) else {
            throw TerminalLauncherError.clipboardUnavailable
        }
    }

}

private actor TerminalSessionArtifactStore {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "TerminalSessionArtifactStore")
    private var lastPrune: ContinuousClock.Instant?

    func write(_ session: TerminalSession) throws -> URL {
        let directory = try Self.sessionArtifactsDirectory()
        try prepareDirectory(directory.deletingLastPathComponent())
        try prepareDirectory(directory)
        try validateDirectory(directory)
        let now = ContinuousClock().now
        if lastPrune.map({ now >= $0.advanced(by: .seconds(3_600)) }) ?? true {
            pruneExpiredSessionArtifacts(in: directory)
            lastPrune = now
        }

        let sessionURL = directory.appendingPathComponent("\(AppConstants.scriptFilenamePrefix)\(session.sessionId).json")
        let temporaryURL = directory.appendingPathComponent(".\(UUID().uuidString).session")
        guard FileManager.default.createFile(
            atPath: temporaryURL.path,
            contents: try session.encoded(),
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        ) else {
            throw TerminalLauncherError.sessionFileWriteFailed
        }
        do {
            try FileManager.default.moveItem(at: temporaryURL, to: sessionURL)
        } catch {
            do {
                try FileManager.default.removeItem(at: temporaryURL)
            } catch {
                logger.warning("[io] \(session.containerName): temporary session cleanup failed: \(error.localizedDescription)")
            }
            throw error
        }
        logger.info("[io] \(session.containerName): wrote terminal session")
        return sessionURL
    }

    func writeFloorScript(helperPath: String, sessionFileURL: URL) throws -> URL {
        try validateDirectory(sessionFileURL.deletingLastPathComponent())
        let scriptURL = sessionFileURL.deletingPathExtension().appendingPathExtension("command")
        let script = TerminalFloorScript.render(helperPath: helperPath, sessionFilePath: sessionFileURL.path)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private static func sessionArtifactsDirectory() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw TerminalLauncherError.applicationSupportNotFound
        }
        return appSupport.appendingPathComponent("\(AppConstants.appSupportDirectoryName)/scripts", isDirectory: true)
    }

    private func validateDirectory(_ directory: URL) throws {
        for url in [directory, directory.deletingLastPathComponent()] {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw TerminalLauncherError.sessionFileWriteFailed
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let permissions = attributes[.posixPermissions] as? NSNumber, permissions.intValue & 0o022 == 0 else {
                throw TerminalLauncherError.sessionFileWriteFailed
            }
        }
    }

    private func prepareDirectory(_ url: URL) throws {
        do {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw TerminalLauncherError.sessionFileWriteFailed
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
    }

    private func pruneExpiredSessionArtifacts(in directory: URL) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            logger.warning("[io] app: stale session cleanup scan failed: \(error.localizedDescription)")
            return
        }
        let cutoff = Date.now.addingTimeInterval(-TerminalSession.lifetime)
        for file in files {
            guard file.pathExtension == "json" || file.pathExtension == "command",
                  file.lastPathComponent.hasPrefix(AppConstants.scriptFilenamePrefix) else {
                continue
            }
            let id = file.deletingPathExtension().lastPathComponent.dropFirst(AppConstants.scriptFilenamePrefix.count)
            guard id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                continue
            }
            let values: URLResourceValues
            do {
                values = try file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            } catch {
                logger.warning("[io] app: session timestamp lookup failed: \(error.localizedDescription)")
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                logger.warning("[io] app: stale session cleanup failed: \(error.localizedDescription)")
            }
        }
    }
}

enum TerminalLauncherError: LocalizedError {
    case appleScriptFailed
    case applicationSupportNotFound
    case sessionFileWriteFailed
    case workspaceNotRunning
    case sessionNotConfirmed
    case clipboardUnavailable

    var errorDescription: String? {
        switch self {
        case .appleScriptFailed: return "Failed to launch terminal via AppleScript."
        case .applicationSupportNotFound: return "Cannot locate the Application Support directory."
        case .sessionFileWriteFailed: return "Could not prepare the terminal session."
        case .workspaceNotRunning: return "The Workspace is not running. Start it before launching a terminal."
        case .sessionNotConfirmed: return "The terminal session could not be confirmed."
        case .clipboardUnavailable: return "The connect command could not be copied to the clipboard."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .appleScriptFailed: return "Check Automation permission in System Settings > Privacy & Security > Automation."
        case .applicationSupportNotFound, .sessionFileWriteFailed: return "Check that Application Support is available, then try again."
        case .workspaceNotRunning: return "Click Start next to the Workspace, then try launching again."
        case .sessionNotConfirmed, .clipboardUnavailable: return "Open a new terminal session from the Workspace and try again."
        }
    }
}
