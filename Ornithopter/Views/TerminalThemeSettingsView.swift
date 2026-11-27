//
//  TerminalThemeSettingsView.swift
//  Ornithopter
//

import AppKit
import SwiftUI

/// Theme list on the left, the selected theme's settings on the right.
/// Selecting a theme makes it the one every terminal uses.
struct TerminalThemeSettingsView: View {
    @ObservedObject private var store = TerminalThemeStore.shared
    /// Kept apart from the store: List writes its selection while SwiftUI is
    /// updating views, and the store publishes, so the store only hears about
    /// it afterwards in onChange.
    @State private var selection: String? = TerminalThemeStore.shared.selectedThemeID

    var body: some View {
        HStack(spacing: 0) {
            themeList
                .frame(width: 210)

            Divider()

            TerminalThemeEditor(store: store)
        }
        .frame(width: SettingsLayout.width, height: 560)
        .onChange(of: selection) { _, id in
            if let id { store.select(id) }
        }
        .onChange(of: store.selectedThemeID) { _, id in
            if selection != id { selection = id }
        }
    }

    private var themeList: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                Section("Built-in Themes") {
                    ForEach(TerminalTheme.builtInThemes) { theme in
                        TerminalThemeRow(theme: theme)
                            .tag(Optional(theme.id))
                    }
                }

                if !store.customThemes.isEmpty {
                    Section("Custom Themes") {
                        ForEach(store.customThemes) { theme in
                            TerminalThemeRow(theme: theme)
                                .tag(Optional(theme.id))
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack(spacing: 0) {
                Button {
                    store.duplicate(store.selectedThemeID)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 26, height: 22)
                }
                .help("Duplicate Theme")

                Divider()
                    .frame(height: 16)

                Button {
                    confirmDelete(store.currentTheme)
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 26, height: 22)
                }
                .help("Delete Theme")
                .disabled(store.currentTheme.isBuiltIn)

                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }

    private func confirmDelete(_ theme: TerminalTheme) {
        guard !theme.isBuiltIn else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            format: NSLocalizedString("Delete the theme “%@”?", comment: "Delete terminal theme confirmation title"),
            theme.name
        )
        alert.informativeText = NSLocalizedString("This can't be undone.", comment: "Delete terminal theme confirmation message")
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: "Delete button"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel button"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.delete(theme.id)
    }
}

private struct TerminalThemeRow: View {
    let theme: TerminalTheme

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(nsColor: TerminalTheme.nsColor(theme.background)))
                .overlay {
                    Text(verbatim: "A")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: TerminalTheme.nsColor(theme.foreground)))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.primary.opacity(0.15))
                }
                .frame(width: 22, height: 16)

            Text(theme.name)
                .lineLimit(1)
        }
    }
}

private struct TerminalThemeEditor: View {
    @ObservedObject var store: TerminalThemeStore

    private static let systemFontTag = ""

    /// The controls edit this copy; onChange saves it to the store, so the
    /// store never publishes in the middle of a view update.
    @State private var draft = TerminalThemeStore.shared.currentTheme

    private var theme: TerminalTheme { draft }
    private var binding: Binding<TerminalTheme> { $draft }

    var body: some View {
        Form {
            Section {
                TerminalThemePreview(theme: theme)
                    .listRowInsets(EdgeInsets())

                if theme.isBuiltIn {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Built-in themes can't be changed. Duplicate one to make your own.")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        Spacer()

                        Button("Duplicate") {
                            store.duplicate(theme.id)
                        }
                    }
                }
            }

            Group {
                Section {
                    TextField("Name", text: binding.name)

                    Picker("Font", selection: binding.fontFamily) {
                        Text("System Monospaced").tag(Self.systemFontTag)
                        Divider()
                        ForEach(fontFamilies, id: \.self) { family in
                            Text(family).tag(family)
                        }
                    }

                    LabeledContent("Size") {
                        Stepper(value: binding.fontSize, in: TerminalTheme.fontSizeRange, step: 1) {
                            Text(verbatim: "\(Int(theme.fontSize)) pt")
                                .monospacedDigit()
                        }
                    }
                }

                Section {
                    Picker("Cursor", selection: binding.cursorShape) {
                        Text("Block").tag(TerminalTheme.CursorShape.block)
                        Text("Underline").tag(TerminalTheme.CursorShape.underline)
                        Text("Bar").tag(TerminalTheme.CursorShape.bar)
                    }
                    .pickerStyle(.segmented)

                    Toggle("Blinking cursor", isOn: binding.cursorBlinks)
                    Toggle("Show bold text in bright colors", isOn: binding.boldIsBright)
                }

                Section("Colors") {
                    colorRow("Background", \.background)
                    colorRow("Text", \.foreground)
                    colorRow("Cursor", \.cursor)
                    colorRow("Selection", \.selection)

                    ansiRow("Normal", range: 0..<8)
                    ansiRow("Bright", range: 8..<16)
                }
            }
            .disabled(theme.isBuiltIn)
        }
        .formStyle(.grouped)
        .onChange(of: draft) { _, theme in
            if theme.id == store.selectedThemeID { store.update(theme) }
        }
        .onChange(of: store.selectedThemeID) { _, _ in
            draft = store.currentTheme
        }
    }

    /// Installed fixed-pitch families, plus the theme's own if it is no
    /// longer installed so the picker still shows it.
    private var fontFamilies: [String] {
        var families = Self.monospacedFamilies
        if !theme.fontFamily.isEmpty, !families.contains(theme.fontFamily) {
            families.insert(theme.fontFamily, at: 0)
        }
        return families
    }

    private static let monospacedFamilies: [String] = {
        let manager = NSFontManager.shared
        return manager.availableFontFamilies.filter { family in
            guard let member = manager.availableMembers(ofFontFamily: family)?.first,
                  let name = member.first as? String,
                  let font = NSFont(name: name, size: 12)
            else { return false }
            return font.isFixedPitch
        }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }()

    private func colorRow(_ title: LocalizedStringKey, _ keyPath: WritableKeyPath<TerminalTheme, String>) -> some View {
        ColorPicker(title, selection: colorBinding { theme in theme[keyPath: keyPath] } set: { theme, value in
            theme[keyPath: keyPath] = value
        }, supportsOpacity: false)
    }

    private func ansiRow(_ title: LocalizedStringKey, range: Range<Int>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                ForEach(range, id: \.self) { index in
                    ColorPicker("", selection: colorBinding { theme in theme.ansi[index] } set: { theme, value in
                        theme.ansi[index] = value
                    }, supportsOpacity: false)
                    .labelsHidden()
                }
            }
        }
    }

    private func colorBinding(
        get: @escaping (TerminalTheme) -> String,
        set: @escaping (inout TerminalTheme, String) -> Void
    ) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: TerminalTheme.nsColor(get(draft))) },
            set: { color in
                guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                let hex = TerminalTheme.hex(
                    red: Int((rgb.redComponent * 255).rounded()),
                    green: Int((rgb.greenComponent * 255).rounded()),
                    blue: Int((rgb.blueComponent * 255).rounded())
                )
                // ColorPicker writes back the color it was given; skip those.
                guard hex != get(draft) else { return }
                set(&draft, hex)
            }
        )
    }
}

/// A few lines of shell output drawn with the theme's font and colors.
private struct TerminalThemePreview: View {
    let theme: TerminalTheme

    private func color(_ hex: String) -> Color { Color(nsColor: TerminalTheme.nsColor(hex)) }
    private func ansi(_ index: Int) -> Color { color(theme.ansi[index]) }
    private var text: Color { color(theme.foreground) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            promptLine("ls")
            Text(verbatim: "docs  ").foregroundColor(ansi(theme.boldIsBright ? 12 : 4)).bold()
                + Text(verbatim: "build.sh  ").foregroundColor(ansi(theme.boldIsBright ? 10 : 2)).bold()
                + Text(verbatim: "notes.txt").foregroundColor(text)
            promptLine("git status --short")
            Text(verbatim: " M ").foregroundColor(ansi(1)) + Text(verbatim: "main.swift").foregroundColor(text)
            Text(verbatim: "?? ").foregroundColor(ansi(1)) + Text(verbatim: "draft.md").foregroundColor(text)
            HStack(spacing: 0) {
                promptLine("")
                cursor
            }
            HStack(spacing: 3) {
                ForEach(0..<TerminalTheme.ansiColorCount, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(ansi(index))
                        .frame(width: 14, height: 8)
                }
            }
            .padding(.top, 6)
        }
        .font(Font(theme.font as CTFont))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(color(theme.background))
    }

    private func promptLine(_ command: String) -> Text {
        Text(verbatim: "user@server").foregroundColor(ansi(2))
            + Text(verbatim: ":").foregroundColor(text)
            + Text(verbatim: "~").foregroundColor(ansi(4))
            + Text(verbatim: "$ \(command)").foregroundColor(text)
    }

    @ViewBuilder
    private var cursor: some View {
        let cursorColor = color(theme.cursor)
        let size = CGFloat(theme.fontSize)
        switch theme.cursorShape {
        case .block:
            Rectangle().fill(cursorColor).frame(width: size * 0.6, height: size * 1.2)
        case .underline:
            Rectangle().fill(cursorColor).frame(width: size * 0.6, height: 2)
                .frame(height: size * 1.2, alignment: .bottom)
        case .bar:
            Rectangle().fill(cursorColor).frame(width: 2, height: size * 1.2)
        }
    }
}
