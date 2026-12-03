import Foundation

public enum KernelConfigurationRequirementClassifier {
    private static let diagnostic = "default kernel not configured for architecture"

    public static func error(for diagnosticOutput: String) -> Workspace.WorkspaceError? {
        guard diagnosticOutput.range(of: diagnostic, options: .caseInsensitive) != nil else {
            return nil
        }

        return .kernelConfigurationRequired(reason: diagnosticOutput)
    }
}
