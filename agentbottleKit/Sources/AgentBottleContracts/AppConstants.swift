import Foundation

/// Centralized identifiers for the agentBottle app. Changing the app name means
/// changing these constants, not hunting through the entire codebase.
public enum AppConstants {
    // MARK: - Namespace

    /// Prefix for container names. Produces names like `agentbottle-a1b2c3d4`.
    public static let containerNamePrefix = "agentbottle-"
    public static let workspaceIDLabel = "com.michalkups.agentbottle.workspace-id"
    public static let containerInstanceLabel = "com.michalkups.agentbottle.instance-id"

    /// Directory name under `~/Library/Application Support/`.
    public static let appSupportDirectoryName = "agentBottle"

    /// Logger subsystem. Groups all app logs under one namespace in Console.app.
    public static let loggerSubsystem = "agentbottle"

    // MARK: - Derived

    /// Session marker prefix inside the guest. Produces paths like `/tmp/ab_sess_<id>`.
    public static let sessionMarkerPrefix = "ab_sess_"

    /// Terminal `.command` wrapper script filename prefix.
    public static let scriptFilenamePrefix = "launch-"
}
