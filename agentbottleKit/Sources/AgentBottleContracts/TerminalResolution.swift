import Foundation

public struct TerminalResolution: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case oneOff
        case workspaceOverride
        case appDefault
        case fallback
    }

    public struct UnavailablePreference: Sendable, Equatable {
        public enum Reason: Sendable, Equatable {
            case notInstalled
            case unknownTerminal
        }

        public let source: Source
        public let rawValue: String
        public let reason: Reason

        public init(source: Source, rawValue: String, reason: Reason) {
            self.source = source
            self.rawValue = rawValue
            self.reason = reason
        }
    }

    public let terminal: TerminalType
    public let source: Source
    public let unavailablePreferences: [UnavailablePreference]

    public init(
        terminal: TerminalType,
        source: Source,
        unavailablePreferences: [UnavailablePreference] = []
    ) {
        self.terminal = terminal
        self.source = source
        self.unavailablePreferences = unavailablePreferences
    }
}

public enum TerminalResolver {
    public static func resolve(
        oneOffTerminal: TerminalType?,
        workspaceOverride: String?,
        appDefault: TerminalType,
        installedTerminals: Set<TerminalType>
    ) -> TerminalResolution {
        var unavailablePreferences: [TerminalResolution.UnavailablePreference] = []

        if let oneOffTerminal {
            if isUsable(oneOffTerminal, installedTerminals: installedTerminals) {
                return TerminalResolution(
                    terminal: oneOffTerminal,
                    source: .oneOff,
                    unavailablePreferences: unavailablePreferences
                )
            }
            unavailablePreferences.append(.init(
                source: .oneOff,
                rawValue: oneOffTerminal.rawValue,
                reason: .notInstalled
            ))
        }

        if let workspaceOverride {
            if let terminal = TerminalType(rawValue: workspaceOverride) {
                if isUsable(terminal, installedTerminals: installedTerminals) {
                    return TerminalResolution(
                        terminal: terminal,
                        source: .workspaceOverride,
                        unavailablePreferences: unavailablePreferences
                    )
                }
                unavailablePreferences.append(.init(
                    source: .workspaceOverride,
                    rawValue: workspaceOverride,
                    reason: .notInstalled
                ))
            } else {
                unavailablePreferences.append(.init(
                    source: .workspaceOverride,
                    rawValue: workspaceOverride,
                    reason: .unknownTerminal
                ))
            }
        }

        if isUsable(appDefault, installedTerminals: installedTerminals) {
            return TerminalResolution(
                terminal: appDefault,
                source: .appDefault,
                unavailablePreferences: unavailablePreferences
            )
        }
        unavailablePreferences.append(.init(
            source: .appDefault,
            rawValue: appDefault.rawValue,
            reason: .notInstalled
        ))

        return TerminalResolution(
            terminal: .terminal,
            source: .fallback,
            unavailablePreferences: unavailablePreferences
        )
    }

    private static func isUsable(_ terminal: TerminalType, installedTerminals: Set<TerminalType>) -> Bool {
        terminal.isBuiltIn || installedTerminals.contains(terminal)
    }
}
