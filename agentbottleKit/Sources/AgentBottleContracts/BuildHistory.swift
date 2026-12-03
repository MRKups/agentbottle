import Foundation

public enum BuildHistoryLevel: String, Codable, Sendable, Hashable {
    case info
    case warning
    case error
}

public enum BuildHistoryCategory: String, Codable, Sendable, Hashable {
    case lifecycle
    case build
    case runtime
}

public enum BuildHistoryOutcome: String, Codable, Sendable, Hashable {
    case succeeded
    case failed
}

public enum WorkspaceBuildStage: String, CaseIterable, Codable, Sendable, Hashable {
    case preparingBuild
    case buildingImage
    case creatingWorkspace
    case startingWorkspace
    case waitingForVM
    case checkingTool
    case ready
    case failed

    public var fraction: Double {
        switch self {
        case .preparingBuild: 0.05
        case .buildingImage: 0.20
        case .creatingWorkspace: 0.45
        case .startingWorkspace: 0.60
        case .waitingForVM: 0.75
        case .checkingTool: 0.90
        case .ready, .failed: 1.00
        }
    }

    public var displayName: String {
        switch self {
        case .preparingBuild: "Preparing build"
        case .buildingImage: "Building tool environment"
        case .creatingWorkspace: "Creating Workspace"
        case .startingWorkspace: "Starting Workspace"
        case .waitingForVM: "Waiting for VM"
        case .checkingTool: "Checking tool"
        case .ready: "Ready"
        case .failed: "Failed"
        }
    }
}

public struct WorkspaceBuildProgress: Sendable, Hashable {
    public let workspaceID: UUID
    public let operationID: UUID
    public let stage: WorkspaceBuildStage
    public let startedAt: Date

    public init(
        workspaceID: UUID,
        operationID: UUID,
        stage: WorkspaceBuildStage,
        startedAt: Date = Date()
    ) {
        self.workspaceID = workspaceID
        self.operationID = operationID
        self.stage = stage
        self.startedAt = startedAt
    }

    public var fraction: Double { stage.fraction }
}

public struct BuildHistoryEntry: Sendable, Hashable, Identifiable {
    public static let maximumMessageUTF8Bytes = 256 * 1024
    public static let truncationSuffix = "\n[truncated]"

    public let recordID: Int64?
    public let workspaceID: UUID
    public let operationID: UUID
    public let timestamp: Date
    public let level: BuildHistoryLevel
    public let category: BuildHistoryCategory
    public let message: String
    public let stage: WorkspaceBuildStage?
    public let outcome: BuildHistoryOutcome?
    public let failureReason: String?
    public let logicalPayloadBytes: Int

    public var id: Int64? { recordID }

    public init(
        recordID: Int64? = nil,
        workspaceID: UUID,
        operationID: UUID,
        timestamp: Date = Date(),
        level: BuildHistoryLevel,
        category: BuildHistoryCategory,
        message: String,
        stage: WorkspaceBuildStage? = nil,
        outcome: BuildHistoryOutcome? = nil,
        failureReason: String? = nil
    ) {
        self.recordID = recordID
        self.workspaceID = workspaceID
        self.operationID = operationID
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = Self.normalizedMessage(message)
        self.stage = stage
        self.outcome = outcome
        self.failureReason = failureReason
        logicalPayloadBytes = Self.payloadByteCount(
            workspaceID: workspaceID,
            operationID: operationID,
            timestamp: timestamp,
            level: level,
            category: category,
            message: self.message,
            stage: stage,
            outcome: outcome,
            failureReason: failureReason
        )
    }

    public static func normalizedMessage(_ message: String) -> String {
        guard message.utf8.count > maximumMessageUTF8Bytes else { return message }

        let suffixBytes = truncationSuffix.utf8.count
        let limit = maximumMessageUTF8Bytes - suffixBytes
        var normalized = String.UnicodeScalarView()
        var byteCount = 0

        for scalar in message.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            guard byteCount + scalarBytes <= limit else { break }
            normalized.append(scalar)
            byteCount += scalarBytes
        }

        return String(normalized) + truncationSuffix
    }

    private static func payloadByteCount(
        workspaceID: UUID,
        operationID: UUID,
        timestamp: Date,
        level: BuildHistoryLevel,
        category: BuildHistoryCategory,
        message: String,
        stage: WorkspaceBuildStage?,
        outcome: BuildHistoryOutcome?,
        failureReason: String?
    ) -> Int {
        [
            workspaceID.uuidString,
            operationID.uuidString,
            String(timestamp.timeIntervalSince1970.bitPattern),
            level.rawValue,
            category.rawValue,
            message,
            stage?.rawValue ?? "",
            outcome?.rawValue ?? "",
            failureReason ?? "",
        ]
        .joined(separator: "|")
        .utf8
        .count
    }
}
