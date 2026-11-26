//
//  OrnithopterApp.swift
//  Ornithopter
//
//

import AppKit
import SwiftUI

@main
struct OrnithopterApp: App {
    @NSApplicationDelegateAdaptor(OrnithopterAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 820, height: 790)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Ornithopter") {
                    AboutPanel.show()
                }
            }

            CommandGroup(replacing: .pasteboard) {
                Button("Cut") {
                    NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("x")

                Button("Copy") {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("c")

                Button("Paste") {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("v")

                Divider()

                Button("Select All") {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("a")
            }
        }

        Settings {
            OrnithopterSettingsView()
        }
    }
}

final class OrnithopterAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        SSHSessionWindowManager.confirmQuitIfNeeded() ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        SSHSessionWindowManager.closeAllSessionsForTermination()
    }
}

private enum AboutPanel {
    static func show() {
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits()])
    }

    /// License notices for bundled open source code. Not localized.
    /// Keep in sync with THIRD_PARTY_NOTICES.md.
    private static func credits() -> NSAttributedString {
        NSAttributedString(
            string: notices,
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]
        )
    }

    private static let notices = """
    SwiftTerm (MIT License)
    Copyright (c) 2019-2022 Miguel de Icaza
    Copyright (c) 2017-2019, The xterm.js authors
    Copyright (c) 2014-2016, SourceLair Private Company
    Copyright (c) 2012-2013, Christopher Jeffrey

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

    libssh2 (BSD 3-Clause License)
    Copyright (C) 2004-2007 Sara Golemon
    Copyright (C) 2005,2006 Mikhail Gusarov
    Copyright (C) 2006-2007 The Written Word, Inc.
    Copyright (C) 2007 Eli Fant
    Copyright (C) 2009-2023 Daniel Stenberg
    Copyright (C) 2008, 2009 Simon Josefsson
    Copyright (C) 2000 Markus Friedl
    Copyright (C) 2015 Microsoft Corp.
    All rights reserved.

    Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met: Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution. Neither the name of the copyright holder nor the names of any other contributors may be used to endorse or promote products derived from this software without specific prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

    OpenSSL (Apache License 2.0)
    Copyright (c) 1998-2026 The OpenSSL Project Authors
    Licensed under the Apache License, Version 2.0: https://www.apache.org/licenses/LICENSE-2.0
    """
}

private struct OrnithopterSettingsView: View {
    @AppStorage("defaultTextEditor") private var defaultTextEditor = AppPreferenceDefaults.textEditor
    @AppStorage("customTextEditor") private var customTextEditor = AppPreferenceDefaults.customTextEditor
    @AppStorage("defaultIdentityFile") private var defaultIdentityFile = AppPreferenceDefaults.defaultIdentityFile
    @AppStorage("autoCloseTerminalTabOnNormalExit") private var autoCloseTerminalTabOnNormalExit = AppPreferenceDefaults.autoCloseTerminalTabOnNormalExit
    @AppStorage("supportedTextFilePatterns") private var supportedTextFilePatterns = AppPreferenceDefaults.supportedTextFilePatterns

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        Text("Default text editor")

                        Spacer()

                        Picker("", selection: $defaultTextEditor) {
                            Text("vi").tag("vi")
                            Text("vim").tag("vim")
                            Text("nano").tag("nano")
                            Text("emacs").tag("emacs")
                            Text("micro").tag("micro")
                            Text("Custom...").tag("custom")
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 220, alignment: .trailing)
                    }

                    if defaultTextEditor == "custom" {
                        TextField("Editor command", text: $customTextEditor)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }

                    Divider()

                    Text("Supported file formats")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextEditor(text: $supportedTextFilePatterns)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 120)
                        .scrollContentBackground(.hidden)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                    Text("Use comma-separated patterns, such as *.txt, *.md, *.py.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(4)
            } label: {
                Text("Editing")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Default SSH private key file")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField("", text: $defaultIdentityFile)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))

                    Text("Used as the default SSH private key file path when creating a new server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(4)
            } label: {
                Text("New server defaults")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Remove every SSH password Ornithopter has stored in macOS Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Spacer()

                        Button(role: .destructive) {
                            removeAllSavedPasswords()
                        } label: {
                            Label("Remove All Saved Passwords", systemImage: "trash")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
                .padding(4)
            } label: {
                Text("Security")
            }

            GroupBox {
                SettingsSwitchRow(
                    title: "Close terminal tabs after normal exit",
                    isOn: $autoCloseTerminalTabOnNormalExit
                )
                    .padding(4)
            } label: {
                Text("Terminal")
            }

            HStack {
                Spacer()

                Button(role: .destructive) {
                    resetSettings()
                } label: {
                    Label("Reset Settings", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(width: 500)
    }

    private func resetSettings() {
        defaultTextEditor = AppPreferenceDefaults.textEditor
        customTextEditor = AppPreferenceDefaults.customTextEditor
        defaultIdentityFile = AppPreferenceDefaults.defaultIdentityFile
        autoCloseTerminalTabOnNormalExit = AppPreferenceDefaults.autoCloseTerminalTabOnNormalExit
        supportedTextFilePatterns = AppPreferenceDefaults.supportedTextFilePatterns
    }

    private func removeAllSavedPasswords() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Remove all saved passwords?", comment: "Remove all saved passwords confirmation title")
        alert.informativeText = NSLocalizedString(
            "This removes every SSH password saved by Ornithopter from macOS Keychain. Server profiles and settings will not be deleted.",
            comment: "Remove all saved passwords confirmation message"
        )
        alert.addButton(withTitle: NSLocalizedString("Remove Passwords", comment: "Remove passwords confirmation button"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel button"))

        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        let status = SSHPasswordKeychain.deleteAllPasswords()
        guard status != errSecSuccess && status != errSecItemNotFound else {
            return
        }

        let failureAlert = NSAlert()
        failureAlert.alertStyle = .critical
        failureAlert.messageText = NSLocalizedString("Could not remove saved passwords.", comment: "Remove all saved passwords failure title")
        failureAlert.informativeText = String(
            format: NSLocalizedString("Keychain returned error code %d.", comment: "Remove all saved passwords failure message"),
            status
        )
        failureAlert.addButton(withTitle: NSLocalizedString("OK", comment: "OK button"))
        failureAlert.runModal()
    }
}

private struct SettingsSwitchRow: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)

            Spacer()

            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .frame(minHeight: 24)
    }
}
