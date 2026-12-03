import Testing
@testable import AgentBottleContracts

@Suite struct TerminalResolutionTests {
    @Test func resolvesPreferencesByPrecedenceAndReportsFallbackReasons() {
        let cases: [(
            oneOff: TerminalType?,
            override: String?,
            appDefault: TerminalType,
            installed: Set<TerminalType>,
            expected: TerminalResolution
        )] = [
            (.ghostty, "iterm2", .alacritty, [.ghostty, .iterm2, .alacritty],
             .init(terminal: .ghostty, source: .oneOff)),
            (nil, "iterm2", .ghostty, [.iterm2, .ghostty], .init(terminal: .iterm2, source: .workspaceOverride)),
            (nil, "ghostty", .iterm2, [.iterm2], .init(
                terminal: .iterm2, source: .appDefault,
                unavailablePreferences: [.init(source: .workspaceOverride, rawValue: "ghostty", reason: .notInstalled)]
            )),
            (nil, "future-terminal", .iterm2, [.iterm2], .init(
                terminal: .iterm2, source: .appDefault,
                unavailablePreferences: [.init(source: .workspaceOverride, rawValue: "future-terminal", reason: .unknownTerminal)]
            )),
            (.ghostty, nil, .iterm2, [], .init(terminal: .terminal, source: .fallback, unavailablePreferences: [
                .init(source: .oneOff, rawValue: "ghostty", reason: .notInstalled),
                .init(source: .appDefault, rawValue: "iterm2", reason: .notInstalled),
            ])),
            (nil, nil, .terminal, [], .init(terminal: .terminal, source: .appDefault)),
            (nil, "wezterm", .terminal, [.wezterm], .init(terminal: .wezterm, source: .workspaceOverride)),
            (nil, "rex", .terminal, [.rex], .init(terminal: .rex, source: .workspaceOverride)),
        ]
        for (oneOff, override, appDefault, installed, expected) in cases {
            let resolution = TerminalResolver.resolve(
                oneOffTerminal: oneOff,
                workspaceOverride: override,
                appDefault: appDefault,
                installedTerminals: installed
            )
            #expect(resolution == expected)
        }
    }
}
