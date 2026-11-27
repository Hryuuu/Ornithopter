//
//  TerminalThemeStore.swift
//  Ornithopter
//

import AppKit
import Combine
import SwiftTerm

/// Holds the built-in and custom terminal themes, remembers which one is in
/// use, and restyles every open terminal view when that theme changes.
final class TerminalThemeStore: ObservableObject {
    static let shared = TerminalThemeStore()

    private static let selectedThemeKey = "terminalThemeID"
    private static let customThemesKey = "terminalCustomThemes"

    @Published private(set) var customThemes: [TerminalTheme]
    @Published private(set) var selectedThemeID: String

    private let defaults: UserDefaults
    private let terminalViews = NSHashTable<TerminalView>.weakObjects()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let custom = Self.loadCustomThemes(from: defaults)
        customThemes = custom
        let storedID = defaults.string(forKey: Self.selectedThemeKey) ?? TerminalTheme.defaultThemeID
        let knownIDs = Set((TerminalTheme.builtInThemes + custom).map(\.id))
        selectedThemeID = knownIDs.contains(storedID) ? storedID : TerminalTheme.defaultThemeID
    }

    var allThemes: [TerminalTheme] { TerminalTheme.builtInThemes + customThemes }

    var currentTheme: TerminalTheme { theme(withID: selectedThemeID) ?? TerminalTheme.defaultTheme }

    func theme(withID id: String) -> TerminalTheme? {
        allThemes.first { $0.id == id }
    }

    func select(_ id: String) {
        guard id != selectedThemeID, theme(withID: id) != nil else { return }
        selectedThemeID = id
        defaults.set(id, forKey: Self.selectedThemeKey)
        applyToAllViews()
    }

    /// Copies a theme into a new custom theme and selects the copy.
    @discardableResult
    func duplicate(_ id: String) -> TerminalTheme {
        var copy = theme(withID: id) ?? currentTheme
        copy.id = UUID().uuidString
        copy.name = uniqueName(for: String(
            format: NSLocalizedString("%@ Copy", comment: "Name of a duplicated terminal theme"),
            copy.name
        ))
        customThemes.append(copy)
        saveCustomThemes()
        select(copy.id)
        return copy
    }

    /// Saves changes to a custom theme. Built-in themes can't be changed.
    func update(_ theme: TerminalTheme) {
        guard !theme.isBuiltIn,
              let index = customThemes.firstIndex(where: { $0.id == theme.id }),
              customThemes[index] != theme
        else { return }
        customThemes[index] = theme
        saveCustomThemes()
        if theme.id == selectedThemeID { applyToAllViews() }
    }

    /// Deletes a custom theme. Built-in themes can't be deleted.
    func delete(_ id: String) {
        guard let index = customThemes.firstIndex(where: { $0.id == id }) else { return }
        customThemes.remove(at: index)
        saveCustomThemes()
        if id == selectedThemeID {
            let next = index > 0 ? customThemes[index - 1].id : TerminalTheme.defaultThemeID
            selectedThemeID = ""
            select(next)
        }
    }

    /// Deletes every custom theme and goes back to the default theme.
    func resetToDefaults() {
        customThemes = []
        defaults.removeObject(forKey: Self.customThemesKey)
        defaults.removeObject(forKey: Self.selectedThemeKey)
        if selectedThemeID != TerminalTheme.defaultThemeID {
            selectedThemeID = TerminalTheme.defaultThemeID
            applyToAllViews()
        }
    }

    // MARK: Terminal views

    /// Styles the view now and again whenever the theme changes.
    func attach(_ view: TerminalView) {
        terminalViews.add(view)
        currentTheme.apply(to: view)
    }

    private func applyToAllViews() {
        let theme = currentTheme
        for view in terminalViews.allObjects {
            theme.apply(to: view)
        }
    }

    // MARK: Storage

    private func uniqueName(for base: String) -> String {
        let names = Set(allThemes.map(\.name))
        guard names.contains(base) else { return base }
        var number = 2
        while names.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    private func saveCustomThemes() {
        guard let data = try? JSONEncoder().encode(customThemes) else { return }
        defaults.set(data, forKey: Self.customThemesKey)
    }

    private static func loadCustomThemes(from defaults: UserDefaults) -> [TerminalTheme] {
        guard let data = defaults.data(forKey: customThemesKey),
              let themes = try? JSONDecoder().decode([TerminalTheme].self, from: data)
        else { return [] }
        return themes
            .filter { !$0.isBuiltIn }
            .map { $0.sanitized() }
    }
}

// MARK: - Applying a theme

extension TerminalTheme {
    var font: NSFont {
        let size = CGFloat(fontSize)
        if !fontFamily.isEmpty,
           let font = NSFontManager.shared.font(withFamily: fontFamily, traits: [], weight: 5, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    var cursorStyle: CursorStyle {
        switch (cursorShape, cursorBlinks) {
        case (.block, true): return .blinkBlock
        case (.block, false): return .steadyBlock
        case (.underline, true): return .blinkUnderline
        case (.underline, false): return .steadyUnderline
        case (.bar, true): return .blinkBar
        case (.bar, false): return .steadyBar
        }
    }

    static func nsColor(_ hex: String) -> NSColor {
        let rgb = rgb(fromHex: hex) ?? (0, 0, 0)
        return NSColor(
            srgbRed: CGFloat(rgb.red) / 255,
            green: CGFloat(rgb.green) / 255,
            blue: CGFloat(rgb.blue) / 255,
            alpha: 1
        )
    }

    private static func terminalColor(_ hex: String) -> SwiftTerm.Color {
        let rgb = rgb(fromHex: hex) ?? (0, 0, 0)
        return SwiftTerm.Color(red: UInt16(rgb.red) * 257, green: UInt16(rgb.green) * 257, blue: UInt16(rgb.blue) * 257)
    }

    func apply(to view: TerminalView) {
        let backgroundColor = Self.nsColor(background)
        // Foreground and background first: the 256-color palette is derived
        // from them when the ANSI colors are installed.
        view.nativeForegroundColor = Self.nsColor(foreground)
        view.nativeBackgroundColor = backgroundColor
        view.layer?.backgroundColor = backgroundColor.cgColor
        view.caretColor = Self.nsColor(cursor)
        view.selectedTextBackgroundColor = Self.nsColor(selection)
        view.useBrightColors = boldIsBright
        view.installColors(ansi.map { Self.terminalColor($0) })

        let font = font
        if view.font.fontName != font.fontName || view.font.pointSize != font.pointSize {
            view.font = font
        }

        view.getTerminal().setCursorStyle(cursorStyle)
        view.needsDisplay = true
    }
}
