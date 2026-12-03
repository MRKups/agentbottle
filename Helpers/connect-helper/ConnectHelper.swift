import Darwin
import Foundation

struct ConnectHelper {
    func run() {
        let arguments = Array(CommandLine.arguments.dropFirst())

        guard arguments.first == "connect" else {
            writeUsage()
            exit(1)
        }

        do {
            let request = try ConnectArgumentParser.parse(Array(arguments.dropFirst()))
            guard isatty(STDIN_FILENO) == 1 else { throw ConnectError.interactiveTerminalRequired }
            let plan = try ConnectWorkflow().prepare(
                request,
                runProcess: ConnectProcessRunner().run,
                wait: Self.wait
            )

            attach(plan)
        } catch {
            writeStderr("agentbottle: \(error.localizedDescription)\n")
            exit(1)
        }
    }

    // DO NOT convert this to Process().run() + waitUntilExit(). Foundation's Process
    // creates a background process group that cannot read from the terminal. The helper
    // must become container exec so the interactive process owns the foreground group.
    func attach(_ plan: ConnectAttachPlan) -> Never {
        fflush(nil)

        var arguments = plan.arguments.map { strdup($0) }
        arguments.append(nil)
        execv(plan.executable, &arguments)

        perror("agentbottle: execv failed")
        exit(127)
    }

    private static func wait(_ delay: TimeInterval) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: delay))
    }

    private func writeUsage() {
        writeStderr("usage: agentbottle connect --session-file <path>\n")
    }

    private func writeStderr(_ string: String) {
        if let data = string.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
