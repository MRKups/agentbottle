import Foundation

public enum TerminalFloorScript {
    public static func render(helperPath: String, sessionFilePath: String) -> String {
        let command = TerminalLaunchPlan.shellCommand(
            executable: helperPath,
            arguments: TerminalLaunchPlan.helperArguments(sessionFilePath: sessionFilePath)
        )
        return "#!/bin/sh\nexec \(command)\n"
    }
}
