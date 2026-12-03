import AgentBottleContracts
import Foundation
import OSLog

public struct RecipeProvisioner: RecipeProvisioningPort, Sendable {
    public static let buildTokenArgument = "AGENTBOTTLE_BUILD_TOKEN"
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "RecipeProvisioner")
    private let imageBuilder: any ImageBuilderPort

    public init(imageBuilder: any ImageBuilderPort) {
        self.imageBuilder = imageBuilder
    }

    public func provision(
        template: CapturedWorkspaceTemplate,
        containerName: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> BuildTranscript {
        try Task.checkCancellation()
        logger.info("[guest] \(containerName): building image for \(template.recipeID)")
        guard template.isValidForBuild, let toolCheck = template.toolCheck else {
            logger.error("[guest] \(containerName): invalid saved build recipe")
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container build", reason: "The saved build recipe is invalid."
            )
        }

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("agentbottle-build-\(UUID())", isDirectory: true)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            logger.error("[io] \(containerName): could not create build directory: \(error.localizedDescription)")
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container build", reason: "Could not create a temporary build folder."
            )
        }
        defer {
            logger.info("[io] \(containerName): removing temporary build folder")
            do {
                try files.removeItem(at: directory)
                logger.info("[io] \(containerName): removed temporary build folder")
            } catch {
                logger.warning("[io] \(containerName): could not remove build folder: \(error.localizedDescription)")
            }
        }

        let dockerfileURL = directory.appendingPathComponent("Dockerfile")
        do {
            // The only build inputs are the app's Dockerfile and a copy of the chosen script.
            try template.build.script.write(
                to: directory.appendingPathComponent("recipe.sh"), atomically: true, encoding: .utf8
            )
            try Self.dockerfile(for: template, toolCheck: toolCheck).write(to: dockerfileURL, atomically: true, encoding: .utf8)
        } catch {
            logger.error("[io] \(containerName): could not stage recipe: \(error.localizedDescription)")
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container build", reason: "Could not save the recipe in the temporary build folder."
            )
        }

        do {
            let transcript = try await imageBuilder.build(
                tag: template.imageReference,
                dockerfilePath: dockerfileURL.path,
                contextDir: directory.path,
                buildArguments: [Self.buildTokenArgument: UUID().uuidString.lowercased()],
                timeout: WorkspaceBuildPolicy.timeout,
                onProgress: onProgress
            )
            if transcript.succeeded {
                logger.info("[guest] \(containerName): built recipe image")
            } else {
                logger.error("[guest] \(containerName): recipe build failed: \(transcript.failureReason)")
            }
            return transcript
        } catch is CancellationError {
            logger.info("[guest] \(containerName): recipe build cancelled")
            throw CancellationError()
        } catch {
            logger.error("[guest] \(containerName): recipe build failed: \(error.localizedDescription)")
            throw error
        }
    }

    private static func dockerfile(for template: CapturedWorkspaceTemplate, toolCheck: RecipeToolCheck) throws -> String {
        let environment = template.build.environment.map { variable in
            let value = variable.value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "ENV \(variable.name)=\"\(value)\""
        }.joined(separator: "\n")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let launchCheck = String(decoding: try encoder.encode(toolCheck.launchCheckArguments), as: UTF8.self)
        return """
            FROM \(template.build.baseImage)
            SHELL ["/bin/bash", "-o", "pipefail", "-c"]
            RUN apt-get update \\
             && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git curl ca-certificates \\
             && rm -rf /var/lib/apt/lists/*

            \(environment)
            COPY recipe.sh /tmp/agentbottle-recipe.sh
            ARG \(buildTokenArgument)
            RUN : "$\(buildTokenArgument)" && /bin/bash -e -o pipefail /tmp/agentbottle-recipe.sh \\
             && rm -f /tmp/agentbottle-recipe.sh
            RUN \(launchCheck)

            WORKDIR \(template.workspaceMountPoint)
            RUN mkdir -p /var/lib/agentbottle && touch /var/lib/agentbottle/.built

            """
    }
}
