import Foundation

enum WorkspaceLifecyclePreflightError: Error {
    case runtimeNotReady
}

struct AlertableError: Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case generic
        case runtimePreflight
    }

    let id = UUID()
    let kind: Kind
    let message: String

    init(message: String) {
        kind = .generic
        self.message = message
    }

    private init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    static var runtimePreflight: AlertableError {
        AlertableError(
            kind: .runtimePreflight,
            message: "Review System to resolve the container setup issue, then try again."
        )
    }
}
