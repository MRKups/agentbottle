import Foundation

public struct TerminalSession: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2
    public static let maximumFileBytes = 4 * 1_024 * 1_024
    public static let lifetime: TimeInterval = 86_400

    public let schemaVersion: Int
    public let containerIdentity: ContainerInstanceIdentity
    public let runtimePath: String
    public let expiresAt: Date
    public let sessionId: String
    public let command: [String]
    public var containerName: String { containerIdentity.name }

    public init(
        containerIdentity: ContainerInstanceIdentity,
        runtimePath: String,
        sessionId: String,
        command: [String]
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.containerIdentity = containerIdentity
        self.runtimePath = runtimePath
        self.expiresAt = Date.now.addingTimeInterval(Self.lifetime)
        self.sessionId = sessionId
        self.command = command
        try validate()
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else {
            throw TerminalSessionError.unsupportedSchemaVersion(schemaVersion)
        }
        containerIdentity = try container.decode(ContainerInstanceIdentity.self, forKey: .containerIdentity)
        runtimePath = try container.decode(String.self, forKey: .runtimePath)
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        command = try container.decode([String].self, forKey: .command)
        try validate()
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> TerminalSession {
        guard data.count <= maximumFileBytes else { throw TerminalSessionError.invalidSessionFile }
        let session = try JSONDecoder().decode(TerminalSession.self, from: data)
        guard session.expiresAt > .now else { throw TerminalSessionError.expired }
        return session
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw TerminalSessionError.unsupportedSchemaVersion(schemaVersion)
        }
        guard containerName.hasPrefix(AppConstants.containerNamePrefix), containerName.utf8.count <= 63,
              containerName.range(of: "\\A[A-Za-z0-9][A-Za-z0-9_.-]*\\z", options: .regularExpression) != nil else {
            throw TerminalSessionError.invalidContainerName
        }
        guard containerIdentity.canVerifyInstance else { throw TerminalSessionError.invalidContainerIdentity }
        guard ContainerRuntime.supportedExecutablePaths.contains(runtimePath) else {
            throw TerminalSessionError.invalidRuntimePath
        }
        guard !command.isEmpty, command.count <= 128,
              command.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 8_192 && !$0.contains("\0") }) else {
            throw TerminalSessionError.invalidCommand
        }
        try Self.validateSessionID(sessionId)
    }

    public static func validateSessionID(_ sessionID: String) throws {
        guard sessionID.count == 32 else {
            throw TerminalSessionError.invalidSessionID(sessionID)
        }

        let lowercaseHex = CharacterSet(charactersIn: "0123456789abcdef")
        guard sessionID.rangeOfCharacter(from: lowercaseHex.inverted) == nil else {
            throw TerminalSessionError.invalidSessionID(sessionID)
        }
    }
}

public enum TerminalSessionError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidContainerName
    case invalidSessionID(String)
    case invalidSessionFile
    case invalidContainerIdentity
    case invalidRuntimePath
    case invalidCommand
    case expired
}

public enum TerminalLaunchRung: Sendable {
    case native
    case terminalAppFloor
    case clipboard
}

public enum TerminalLaunchPlan {
    public static func rungs(for terminal: TerminalType) -> [TerminalLaunchRung] {
        switch terminal {
        case .terminal:
            [.terminalAppFloor, .clipboard]
        case .ghostty, .iterm2, .alacritty, .kitty, .wezterm, .rex:
            [.native, .terminalAppFloor, .clipboard]
        }
    }

    public static func appleScriptSource(
        for terminal: TerminalType,
        executable: String,
        arguments: [String]
    ) -> String? {
        let command = shellCommand(executable: executable, arguments: arguments)
        let commandLiteral = appleScriptStringLiteral(command)
        switch terminal {
        case .ghostty:
            return """
            tell application "Ghostty"
                set cfg to new surface configuration
                tell cfg
                    set its command to \(commandLiteral)
                    set its wait after command to true
                end tell
                new window with configuration cfg
                activate
            end tell
            """
        case .iterm2:
            return """
            tell application id "com.googlecode.iterm2"
                create window with default profile command \(commandLiteral)
                activate
            end tell
            """
        case .rex:
            return """
            tell application id "com.superlogical.rex"
                new session running \(commandLiteral)
                activate
            end tell
            """
        case .terminal, .kitty, .alacritty, .wezterm:
            return nil
        }
    }

    public static func alacrittyIPCArguments(executable: String, arguments: [String]) -> [String] {
        ["msg", "create-window", "--hold", "-e", executable] + arguments
    }

    public static func alacrittyDirectArguments(executable: String, arguments: [String]) -> [String] {
        ["--hold", "-e", executable] + arguments
    }

    public static func kittyDirectArguments(executable: String, arguments: [String]) -> [String] {
        ["--hold", "--", executable] + arguments
    }

    public static func weztermIPCArguments(executable: String, arguments: [String]) -> [String] {
        ["cli", "spawn", "--new-window", "--", executable] + arguments
    }

    public static func weztermDirectArguments(executable: String, arguments: [String]) -> [String] {
        ["start", "--", executable] + arguments
    }

    public static func helperArguments(sessionFilePath: String, gateTimeout: Int = 3) -> [String] {
        ["connect", "--gate-timeout", String(gateTimeout), "--session-file", sessionFilePath]
    }

    public static func shellCommand(executable: String, arguments: [String]) -> String {
        ([executable] + arguments).map(posixShellQuoted).joined(separator: " ")
    }

    public static func appleScriptStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    private static func posixShellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
    }
}
