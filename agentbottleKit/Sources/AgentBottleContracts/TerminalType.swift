public enum TerminalType: String, Sendable, Codable, CaseIterable {
    case terminal
    case ghostty
    case iterm2
    case kitty
    case alacritty
    case wezterm
    case rex

    public var displayName: String {
        switch self {
        case .terminal:  return "Terminal.app"
        case .ghostty:   return "Ghostty"
        case .iterm2:    return "iTerm2"
        case .kitty:     return "Kitty"
        case .alacritty: return "Alacritty"
        case .wezterm:   return "WezTerm"
        case .rex:       return "Rex"
        }
    }

    public var iconName: String {
        switch self {
        case .terminal: return "apple.terminal"
        default:        return "terminal.fill"
        }
    }

    public var bundleIdentifier: String {
        bundleIdentifiers[0]
    }

    public var bundleIdentifiers: [String] {
        switch self {
        case .terminal:  return ["com.apple.Terminal"]
        case .ghostty:   return ["com.mitchellh.ghostty"]
        case .iterm2:    return ["com.googlecode.iterm2"]
        case .kitty:     return ["net.kovidgoyal.kitty"]
        case .alacritty: return ["org.alacritty"]
        case .wezterm:   return ["com.github.wez.wezterm"]
        case .rex:       return ["com.superlogical.rex"]
        }
    }

    public var isBuiltIn: Bool {
        self == .terminal
    }

}
