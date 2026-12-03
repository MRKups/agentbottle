import Foundation

enum Route: Hashable {
    case workspaces
    case catalog
    case recipeEditor
    case recipeDetail(String)
    case terminals
    case system
    case settings
    case workspaceDetail(UUID)

    var sidebarSelection: SidebarSelection {
        switch self {
        case .workspaces, .workspaceDetail:
            return .workspaces
        case .catalog, .recipeEditor, .recipeDetail:
            return .catalog
        case .terminals:
            return .terminals
        case .system:
            return .system
        case .settings:
            return .settings
        }
    }
}

enum SidebarSelection: String, Hashable, CaseIterable {
    case workspaces
    case catalog
    case terminals
    case system
    case settings

    var route: Route {
        switch self {
        case .workspaces: .workspaces
        case .catalog: .catalog
        case .terminals: .terminals
        case .system: .system
        case .settings: .settings
        }
    }

    var displayTitle: String {
        switch self {
        case .workspaces: "Workspaces"
        case .catalog: "Catalog"
        case .terminals: "Terminals"
        case .system: "System"
        case .settings: "Settings"
        }
    }

    var symbolName: String {
        switch self {
        case .workspaces: "shippingbox"
        case .catalog: "brain"
        case .terminals: "terminal"
        case .system: "desktopcomputer.badge.checkmark"
        case .settings: "gearshape"
        }
    }
}
