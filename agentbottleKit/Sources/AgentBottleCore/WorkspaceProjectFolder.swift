import AgentBottleContracts
import Darwin
import Foundation

public enum WorkspaceProjectFolderError: Error, LocalizedError, Sendable, Equatable {
    case invalidPath
    case protectedFolder
    case unavailable
    case changed

    public var errorDescription: String? {
        switch self {
        case .invalidPath: "This folder path cannot be shared with a Workspace."
        case .protectedFolder: "This folder contains system files or private account data."
        case .unavailable: "The project folder is missing or could not be opened."
        case .changed: "The project folder moved or now points to a different folder."
        }
    }

    public var recoverySuggestion: String? {
        "Choose an individual project folder on this Mac. A Workspace can read and change its files."
    }
}

enum WorkspaceProjectFolder {
    static func verify(_ workspace: Workspace) throws(WorkspaceProjectFolderError) {
        let folder = workspace.projectPath
        guard try resolve(folder).path == folder.path else { throw .changed }
        if let expected = workspace.projectFolderIdentity, try identity(of: folder) != expected {
            throw .changed
        }
    }

    static func identity(of folder: URL) throws(WorkspaceProjectFolderError) -> WorkspaceFolderIdentity {
        var information = stat()
        guard lstat(folder.path, &information) == 0, information.st_mode & S_IFMT == S_IFDIR else {
            throw .unavailable
        }
        let volume: String?
        do {
            volume = try folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        } catch {
            throw .unavailable
        }
        return WorkspaceFolderIdentity(
            volume: volume ?? String(information.st_dev),
            inode: information.st_ino,
            birthSeconds: information.st_birthtimespec.tv_sec,
            birthNanoseconds: information.st_birthtimespec.tv_nsec
        )
    }

    static func resolve(_ url: URL) throws(WorkspaceProjectFolderError) -> URL {
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
              url.path.hasPrefix("/"), url.path.rangeOfCharacter(from: .controlCharacters) == nil,
              !url.path.contains(":") else {
            throw .invalidPath
        }
        let folder = canonical(url)
        guard folder.path.rangeOfCharacter(from: .controlCharacters) == nil, !folder.path.contains(":") else {
            throw .invalidPath
        }

        let files = FileManager.default
        let home = canonical(files.homeDirectoryForCurrentUser)
        let protectedHomePaths = [
            ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config", ".local",
            "Library/Application Support/\(AppConstants.appSupportDirectoryName)",
            "Library/Application Support/com.apple.container",
            "Library/Preferences", "Library/Keychains",
        ]
        var protectedFolders = protectedHomePaths.map { home.appendingPathComponent($0) }
        protectedFolders += [
            "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin",
            "/private/etc", "/private/var/db", "/opt/homebrew",
        ].map { URL(fileURLWithPath: $0) }
        let app = Bundle.main.bundleURL
        if app.pathExtension == "app" { protectedFolders.append(app) }

        let candidate = components(folder)
        let volumeRoots = ["users", "volumes"]
        if components(home).starts(with: candidate)
            || ((2...3).contains(candidate.count) && volumeRoots.contains(candidate[1]))
            || protectedFolders.contains(where: { protectedFolder in
                let protectedPath = components(canonical(protectedFolder))
                return candidate.starts(with: protectedPath) || protectedPath.starts(with: candidate)
            }) {
            throw .protectedFolder
        }

        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw .unavailable
        }
        return folder
    }

    private static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func components(_ url: URL) -> [String] {
        url.pathComponents.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }
}
