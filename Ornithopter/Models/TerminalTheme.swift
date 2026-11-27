//
//  TerminalTheme.swift
//  Ornithopter
//

import Foundation

/// Colors, font and cursor for every terminal view. Colors are stored as
/// "#RRGGBB" so a theme stays plain JSON in user defaults.
struct TerminalTheme: Codable, Identifiable, Equatable, Hashable {
    enum CursorShape: String, Codable, CaseIterable {
        case block
        case underline
        case bar
    }

    static let ansiColorCount = 16

    var id: String
    var name: String
    var background: String
    var foreground: String
    var cursor: String
    var selection: String
    /// Normal colors 0-7 followed by bright colors 8-15.
    var ansi: [String]
    /// Font family name. Empty means the system monospaced font.
    var fontFamily: String = ""
    var fontSize: Double = 13
    var cursorShape: CursorShape = .block
    var cursorBlinks: Bool = true
    var boldIsBright: Bool = true

    var isBuiltIn: Bool { id.hasPrefix(Self.builtInPrefix) }

    static let builtInPrefix = "builtin."
    static let fontSizeRange: ClosedRange<Double> = 8...32

    /// Keeps a decoded theme usable even if the stored data was edited by hand.
    func sanitized() -> TerminalTheme {
        var theme = self
        let fallback = Self.defaultTheme
        func color(_ value: String, _ fallbackValue: String) -> String {
            Self.rgb(fromHex: value) == nil ? fallbackValue : value
        }
        theme.background = color(background, fallback.background)
        theme.foreground = color(foreground, fallback.foreground)
        theme.cursor = color(cursor, fallback.cursor)
        theme.selection = color(selection, fallback.selection)
        theme.ansi = (0..<Self.ansiColorCount).map { index in
            index < ansi.count ? color(ansi[index], fallback.ansi[index]) : fallback.ansi[index]
        }
        theme.fontSize = min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        return theme
    }

    /// Parses "#RRGGBB" (the leading "#" is optional) into 0-255 components.
    static func rgb(fromHex hex: String) -> (red: Int, green: Int, blue: Int)? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = Int(text, radix: 16) else { return nil }
        return ((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF)
    }

    static func hex(red: Int, green: Int, blue: Int) -> String {
        func clamp(_ value: Int) -> Int { min(max(value, 0), 255) }
        return String(format: "#%02X%02X%02X", clamp(red), clamp(green), clamp(blue))
    }
}

// MARK: - Built-in presets
//
// Palettes other than Ornithopter's own follow their published sources:
// Solarized (altercation/solarized Xresources), Dracula (draculatheme.com/spec),
// Nord (nordtheme/nord nord.css, nord-iterm2 mapping), Gruvbox (morhetz/gruvbox
// gruvbox.vim terminal colors) and One Dark (Atom one-dark-syntax colors with
// the onedark.vim terminal mapping). Selection colors are Ornithopter's choice
// where a source draws the selection by inverting text.

extension TerminalTheme {
    static let defaultThemeID = builtInPrefix + "ornithopter-dark"

    /// The palette SwiftTerm uses when nothing is installed (Terminal.app's).
    private static let terminalAppANSI = [
        "#000000", "#C23621", "#25BC24", "#ADAD27", "#492EE1", "#D338D3", "#33BBC8", "#CBCCCD",
        "#818383", "#FC391F", "#31E722", "#EAEC23", "#5833FF", "#F935F8", "#14F0F0", "#E9EBEB"
    ]

    private static let solarizedANSI = [
        "#073642", "#DC322F", "#859900", "#B58900", "#268BD2", "#D33682", "#2AA198", "#EEE8D5",
        "#002B36", "#CB4B16", "#586E75", "#657B83", "#839496", "#6C71C4", "#93A1A1", "#FDF6E3"
    ]

    /// The look Ornithopter shipped with before themes existed.
    static let defaultTheme = TerminalTheme(
        id: defaultThemeID,
        name: "Ornithopter Dark",
        background: "#080808",
        foreground: "#E0E0E0",
        cursor: "#A6F29E",
        selection: "#3F638B",
        ansi: terminalAppANSI
    )

    static let builtInThemes: [TerminalTheme] = [
        defaultTheme,
        TerminalTheme(
            id: builtInPrefix + "ornithopter-light",
            name: "Ornithopter Light",
            background: "#FFFFFF",
            foreground: "#1E1E1E",
            cursor: "#4F4F4F",
            selection: "#B4D5FE",
            ansi: [
                "#000000", "#C23621", "#1F8F1E", "#8A7A00", "#3A26C2", "#B12FB1", "#1F8C99", "#BFBFBF",
                "#686868", "#E3341C", "#24A81F", "#A69500", "#4C2EF0", "#D134D0", "#18A6B3", "#E5E5E5"
            ]
        ),
        TerminalTheme(
            id: builtInPrefix + "solarized-dark",
            name: "Solarized Dark",
            background: "#002B36",
            foreground: "#839496",
            cursor: "#93A1A1",
            selection: "#073642",
            ansi: solarizedANSI
        ),
        TerminalTheme(
            id: builtInPrefix + "solarized-light",
            name: "Solarized Light",
            background: "#FDF6E3",
            foreground: "#657B83",
            cursor: "#586E75",
            selection: "#EEE8D5",
            ansi: solarizedANSI
        ),
        TerminalTheme(
            id: builtInPrefix + "dracula",
            name: "Dracula",
            background: "#282A36",
            foreground: "#F8F8F2",
            cursor: "#F8F8F2",
            selection: "#44475A",
            ansi: [
                "#21222C", "#FF5555", "#50FA7B", "#F1FA8C", "#BD93F9", "#FF79C6", "#8BE9FD", "#F8F8F2",
                "#6272A4", "#FF6E6E", "#69FF94", "#FFFFA5", "#D6ACFF", "#FF92DF", "#A4FFFF", "#FFFFFF"
            ]
        ),
        TerminalTheme(
            id: builtInPrefix + "one-dark",
            name: "One Dark",
            background: "#282C34",
            foreground: "#ABB2BF",
            cursor: "#528BFF",
            selection: "#3E4452",
            ansi: [
                "#282C34", "#E06C75", "#98C379", "#E5C07B", "#61AFEF", "#C678DD", "#56B6C2", "#ABB2BF",
                "#3E4452", "#BE5046", "#98C379", "#D19A66", "#61AFEF", "#C678DD", "#56B6C2", "#5C6370"
            ]
        ),
        TerminalTheme(
            id: builtInPrefix + "nord",
            name: "Nord",
            background: "#2E3440",
            foreground: "#D8DEE9",
            cursor: "#D8DEE9",
            selection: "#4C566A",
            ansi: [
                "#3B4252", "#BF616A", "#A3BE8C", "#EBCB8B", "#81A1C1", "#B48EAD", "#88C0D0", "#E5E9F0",
                "#4C566A", "#BF616A", "#A3BE8C", "#EBCB8B", "#81A1C1", "#B48EAD", "#8FBCBB", "#ECEFF4"
            ]
        ),
        TerminalTheme(
            id: builtInPrefix + "gruvbox-dark",
            name: "Gruvbox Dark",
            background: "#282828",
            foreground: "#EBDBB2",
            cursor: "#EBDBB2",
            selection: "#504945",
            ansi: [
                "#282828", "#CC241D", "#98971A", "#D79921", "#458588", "#B16286", "#689D6A", "#A89984",
                "#928374", "#FB4934", "#B8BB26", "#FABD2F", "#83A598", "#D3869B", "#8EC07C", "#EBDBB2"
            ]
        )
    ]
}
