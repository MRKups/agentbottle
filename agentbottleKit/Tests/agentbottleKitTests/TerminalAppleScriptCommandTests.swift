import Testing
@testable import AgentBottleContracts

@Suite struct TerminalAppleScriptCommandTests {
    @Test func appleScriptLiteralEscapesShellQuotesAndBackslashes() {
        let literal = TerminalLaunchPlan.appleScriptStringLiteral(
            "agentbottle connect sh -c \"/bin/bash -il; exit 0\" \\workspace"
        )

        #expect(literal == "\"agentbottle connect sh -c \\\"/bin/bash -il; exit 0\\\" \\\\workspace\"")
    }

    @Test func appleScriptSourceKeepsGhosttyAndTargetsITerm2ByBundleIdentifier() throws {
        let executable = "/Applications/agentBottle.app/Contents/Resources/agentbottle"
        let arguments = TerminalLaunchPlan.helperArguments(sessionFilePath: "/tmp/session.json")

        let ghostty = try #require(
            TerminalLaunchPlan.appleScriptSource(for: .ghostty, executable: executable, arguments: arguments)
        )
        #expect(ghostty.contains("tell application \"Ghostty\""))
        #expect(ghostty.contains("set its wait after command to true"))

        let iterm2 = try #require(
            TerminalLaunchPlan.appleScriptSource(for: .iterm2, executable: executable, arguments: arguments)
        )
        #expect(iterm2.contains("tell application id \"com.googlecode.iterm2\""))
        #expect(iterm2.contains("create window with default profile command"))

        let rex = try #require(
            TerminalLaunchPlan.appleScriptSource(for: .rex, executable: executable, arguments: arguments)
        )
        #expect(rex.contains("tell application id \"com.superlogical.rex\""))
        #expect(rex.contains("new session running"))
        #expect(rex.contains("activate"))

        #expect(TerminalLaunchPlan.appleScriptSource(for: .terminal, executable: executable, arguments: arguments) == nil)
        #expect(TerminalLaunchPlan.appleScriptSource(for: .kitty, executable: executable, arguments: arguments) == nil)
        #expect(TerminalLaunchPlan.appleScriptSource(for: .alacritty, executable: executable, arguments: arguments) == nil)
        #expect(TerminalLaunchPlan.appleScriptSource(for: .wezterm, executable: executable, arguments: arguments) == nil)
    }

    @Test func directAndIPCArgumentsPreserveExecutableAndHelperArguments() {
        let helper = "/Applications/agentBottle.app/Contents/Resources/agentbottle"
        let args = ["connect", "--gate-timeout", "3", "--session-file", "/tmp/s.json"]

        #expect(
            TerminalLaunchPlan.alacrittyIPCArguments(executable: helper, arguments: args)
                == ["msg", "create-window", "--hold", "-e", helper] + args
        )
        #expect(
            TerminalLaunchPlan.alacrittyDirectArguments(executable: helper, arguments: args)
                == ["--hold", "-e", helper] + args
        )
        #expect(
            TerminalLaunchPlan.kittyDirectArguments(executable: helper, arguments: args)
                == ["--hold", "--", helper] + args
        )
        #expect(
            TerminalLaunchPlan.weztermIPCArguments(executable: helper, arguments: args)
                == ["cli", "spawn", "--new-window", "--", helper] + args
        )
        #expect(
            TerminalLaunchPlan.weztermDirectArguments(executable: helper, arguments: args)
                == ["start", "--", helper] + args
        )
    }
}
