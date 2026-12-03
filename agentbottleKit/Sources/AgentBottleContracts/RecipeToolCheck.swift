import Foundation

/// Commands for checking the installed executable inside Linux. A custom check cannot replace it.
public struct RecipeToolCheck: Sendable, Equatable {
    public let executable: String
    public let detectionCommand: String?

    public init(executable: String, detectionCommand: String? = nil) {
        self.executable = executable
        self.detectionCommand = detectionCommand
    }

    public var lookupArguments: [String] {
        arguments(for: Self.lookup)
    }

    public var launchCheckArguments: [String] {
        arguments(for: Self.requireExecutable)
    }

    public var readinessArguments: [String] {
        guard let detectionCommand else { return launchCheckArguments }
        // Pass the detection command separately. It runs only if the launch executable exists.
        return arguments(for: Self.requireExecutable + "\n" + #"exec /bin/bash -c "$2""#) + [detectionCommand]
    }

    static func missingExecutable(in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let marker = line.range(of: missingExecutablePrefix) else { continue }
            let executable = line[marker.upperBound...].trimmingCharacters(in: .whitespaces)
            if BuildRecipe.isLaunchExecutable(executable) { return executable }
        }
        return nil
    }

    private func arguments(for script: String) -> [String] {
        ["/bin/bash", "-c", script, "agentbottle-tool-check", executable]
    }

    private static let lookup = #"""
        case "$1" in
            /*) test -f "$1" && test -x "$1" && printf '%s\n' "$1" ;;
            *) path=$(type -P -- "$1") && test -f "$path" && test -x "$path" && printf '%s\n' "$path" ;;
        esac
        """#

    private static let missingExecutablePrefix = "agentBottle: launch executable not found: "
    private static let requireExecutable = """
        \(lookup) >/dev/null || {
            echo "\(missingExecutablePrefix)$1" >&2
            exit 1
        }
        """
}
