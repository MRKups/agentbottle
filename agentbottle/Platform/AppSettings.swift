import AppKit
import Foundation
import Observation
import AgentBottleContracts

@MainActor
@Observable
final class AppSettings {
    private static let defaultTerminalKey = "defaultTerminal"
    private static let appearanceKey = "appearance"
    private static let transparencyKey = "transparency"

    private let defaults: UserDefaults

    var defaultTerminal: TerminalType {
        didSet {
            defaults.set(defaultTerminal.rawValue, forKey: Self.defaultTerminalKey)
        }
    }

    var appearance: Appearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
        }
    }

    var transparency: Transparency {
        didSet {
            if transparency != oldValue {
                defaults.set(transparency.rawValue, forKey: Self.transparencyKey)
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaultTerminal = TerminalType(rawValue: defaults.string(forKey: Self.defaultTerminalKey) ?? "") ?? .terminal
        appearance = Appearance(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        transparency = Transparency(rawValue: defaults.string(forKey: Self.transparencyKey) ?? "") ?? .solid
    }
}

extension AppSettings {
    enum Appearance: String, CaseIterable {
        case system
        case light
        case dark

        var displayName: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        var nsAppearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }

    }

    enum Transparency: String, CaseIterable {
        case solid
        case frosted

        var displayName: String {
            switch self {
            case .solid: "Solid"
            case .frosted: "Frosted"
            }
        }
    }
}
