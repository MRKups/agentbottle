import AgentBottleContracts
import Foundation
import OSLog

public actor LocalRecipeStore {
    public struct LoadReport: Sendable {
        public let recipes: [BuildRecipe]
        public let unreadableCount: Int
    }

    public enum StoreError: LocalizedError, Sendable, Equatable {
        case invalidName, invalidExecutable, invalidDetectionCommand, invalidScript, invalidScriptFile
        case tooManyRecipes, couldNotRead, couldNotSave, couldNotRemove

        public var errorDescription: String? {
            switch self {
            case .invalidName: "The recipe name is empty or invalid."
            case .invalidExecutable: "The launch command is not an executable name or Linux path."
            case .invalidDetectionCommand: "The detection command is too long or contains invalid text."
            case .invalidScript: "The script is empty, too large, or contains invalid text."
            case .invalidScriptFile: "Could not import this script."
            case .tooManyRecipes: "The Catalog has reached its local recipe limit."
            case .couldNotRead: "Could not read the saved recipes."
            case .couldNotSave: "Could not save the recipe."
            case .couldNotRemove: "Could not remove the recipe."
            }
        }

        public var recoverySuggestion: String? {
            switch self {
            case .invalidName: "Enter a short name on one line (at most 128 bytes)."
            case .invalidExecutable: "Enter a command such as my-agent or /usr/local/bin/my-agent, without arguments. Install it outside /workspace."
            case .invalidDetectionCommand: "Enter one line of Bash (at most 4,096 bytes), or leave it blank."
            case .invalidScript: "Enter a plain-text Bash script of at most 512 KB."
            case .invalidScriptFile: "Choose a readable, nonempty UTF-8 .sh file of at most 512 KB."
            case .tooManyRecipes: "Remove an unused local recipe and try again."
            case .couldNotRead, .couldNotSave, .couldNotRemove:
                "Check the Recipes folder in agentBottle's Application Support folder and try again."
            }
        }
    }

    private struct SavedRecipe: Codable {
        let id: String
        let name: String
        let executable: String
        let script: String
        let detectionCommand: String?

        var recipe: BuildRecipe {
            BuildRecipe(
                id: id,
                metadata: RecipeMetadata(name: name, summary: "Local build recipe"),
                build: RecipeBuild(script: script),
                launch: [executable],
                detectionCommand: detectionCommand
            )
        }
    }

    private static let limit = 64
    private static let recordLimit = 6 * RecipeBuild.maximumScriptBytes + 32_768
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "LocalRecipeStore")
    private let directoryOverride: URL?

    public init(directory: URL? = nil) {
        directoryOverride = directory
    }

    public func load() throws(StoreError) -> [BuildRecipe] {
        try loadReport().recipes
    }

    public func loadReport() throws(StoreError) -> LoadReport {
        logger.info("[io] app: reading local recipes")
        do {
            let urls = try recipeURLs(in: directory())
            var recipes: [BuildRecipe] = []
            var unreadableCount = 0
            for url in urls {
                do {
                    let data = try readFile(at: url, limit: Self.recordLimit)
                    let saved = try JSONDecoder().decode(SavedRecipe.self, from: data)
                    let recipe = saved.recipe
                    guard url.deletingPathExtension().lastPathComponent == saved.id, recipe.isValid else {
                        throw StoreError.couldNotRead
                    }
                    recipes.append(recipe)
                } catch {
                    unreadableCount += 1
                    logger.warning("[io] app: skipped unreadable recipe \(url.lastPathComponent)")
                }
            }
            logger.info("[io] app: loaded \(recipes.count) local recipes")
            return LoadReport(recipes: recipes, unreadableCount: unreadableCount)
        } catch {
            logger.error("[io] app: could not read local recipes: \(error.localizedDescription)")
            throw .couldNotRead
        }
    }

    public func readScript(at url: URL) throws(StoreError) -> String {
        logger.info("[io] app: reading a recipe script")
        do {
            guard url.isFileURL, url.pathExtension.lowercased() == "sh" else { throw StoreError.invalidScriptFile }
            let data = try readFile(at: url, limit: RecipeBuild.maximumScriptBytes)
            guard let text = String(data: data, encoding: .utf8) else { throw StoreError.invalidScriptFile }
            let script = try Self.normalizedScript(text)
            logger.info("[io] app: read recipe script")
            return script
        } catch {
            logger.error("[io] app: could not read recipe script")
            throw .invalidScriptFile
        }
    }

    public func add(_ draft: LocalRecipeDraft) throws(StoreError) -> BuildRecipe {
        logger.info("[action] app: saving a local recipe")
        do {
            let recipe = try save(draft)
            logger.info("[io] app: saved local recipe \(recipe.id)")
            return recipe
        } catch {
            logger.error("[io] app: could not save local recipe: \(error.localizedDescription)")
            throw error
        }
    }

    public func remove(id: String) throws(StoreError) {
        logger.info("[action] app: removing a local recipe")
        do {
            guard Self.isLocalID(id) else { throw StoreError.couldNotRemove }
            let url = try directory().appendingPathComponent(id).appendingPathExtension("json")
            guard try isRegularFile(url) else { throw StoreError.couldNotRemove }
            try FileManager.default.removeItem(at: url)
            logger.info("[io] app: removed local recipe \(id)")
        } catch {
            logger.error("[io] app: could not remove local recipe: \(error.localizedDescription)")
            throw .couldNotRemove
        }
    }

    private func save(_ draft: LocalRecipeDraft) throws(StoreError) -> BuildRecipe {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let executable = draft.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 128,
               name.rangeOfCharacter(from: .controlCharacters) == nil else { throw .invalidName }
        guard BuildRecipe.isLaunchExecutable(executable),
              executable != "/workspace", !executable.hasPrefix("/workspace/") else { throw .invalidExecutable }
        let script = try Self.normalizedScript(draft.script)
        let check = draft.detectionCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detectionCommand = check == "" ? nil : check
        if let detectionCommand, !BuildRecipe.isValidDetectionCommand(detectionCommand) {
            throw .invalidDetectionCommand
        }
        let record = SavedRecipe(
            id: "local-\(UUID().uuidString.lowercased())", name: name, executable: executable, script: script,
            detectionCommand: detectionCommand
        )
        do {
            let folder = try directory()
            guard try recipeURLs(in: folder).count < Self.limit else { throw StoreError.tooManyRecipes }
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let url = folder.appendingPathComponent(record.id).appendingPathExtension("json")
            try JSONEncoder().encode(record).write(to: url, options: .atomic)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .couldNotSave
        }
        return record.recipe
    }

    private static func normalizedScript(_ text: String) throws(StoreError) -> String {
        guard text.utf8.count <= RecipeBuild.maximumScriptBytes else { throw .invalidScript }
        var script = text
        if script.hasPrefix("\u{FEFF}") { script.removeFirst() }
        script = script.replacingOccurrences(of: "\r\n", with: "\n")
        guard RecipeBuild.isValidScript(script) else { throw .invalidScript }
        return script
    }

    private func directory() throws -> URL {
        if let directoryOverride { return directoryOverride }
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        return appSupport.appendingPathComponent(AppConstants.appSupportDirectoryName, isDirectory: true)
            .appendingPathComponent("Recipes", isDirectory: true)
    }

    private func recipeURLs(in directory: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && Self.isLocalID($0.deletingPathExtension().lastPathComponent) }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func isRegularFile(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    private func readFile(at url: URL, limit: Int) throws -> Data {
        guard try isRegularFile(url) else { throw StoreError.invalidScript }
        let file = try FileHandle(forReadingFrom: url)
        defer {
            do {
                try file.close()
            } catch {
                logger.warning("[io] app: could not close recipe file: \(error.localizedDescription)")
            }
        }
        guard let data = try file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw StoreError.invalidScript
        }
        return data
    }

    private static func isLocalID(_ id: String) -> Bool {
        guard id.hasPrefix("local-"), let uuid = UUID(uuidString: String(id.dropFirst("local-".count))) else { return false }
        return id == "local-\(uuid.uuidString.lowercased())"
    }
}
