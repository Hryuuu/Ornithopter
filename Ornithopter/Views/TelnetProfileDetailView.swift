//
//  TelnetProfileDetailView.swift
//  Ornithopter
//

import SwiftUI

/// Settings for a Telnet or raw TCP profile. Separate from the SSH detail view.
struct TelnetProfileDetailView: View {
    @Binding var profile: ServerProfile
    let connectAction: (ServerProfile) -> Void
    let deleteAction: () -> Void

    private var canConnect: Bool {
        !profile.telnet.trimmedHost.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Name", text: $profile.name)

                        HStack {
                            TextField("Host", text: $profile.telnet.host)
                            Stepper(value: $profile.telnet.port, in: 1...65535) {
                                TextField("Port", value: port, format: .number)
                                    .frame(width: 96)
                            }
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(4)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        SerialSettingRow("Protocol") {
                            Picker("", selection: $profile.telnet.mode) {
                                Text(verbatim: "Telnet").tag(TelnetSettings.Mode.telnet)
                                Text(verbatim: "Raw TCP").tag(TelnetSettings.Mode.raw)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        SettingsHelpText(profile.telnet.mode == .telnet
                            ? "Telnet negotiates echo, terminal type and window size with the server."
                            : "Raw TCP sends and receives bytes as they are, for device servers such as ser2net.")

                        SettingsDivider()

                        SerialSettingRow("Return key sends") {
                            Picker("", selection: $profile.telnet.lineEnding) {
                                Text(verbatim: "CR+LF").tag(TelnetSettings.LineEnding.crlf)
                                Text(verbatim: "CR+NUL").tag(TelnetSettings.LineEnding.crnul)
                                Text(verbatim: "CR").tag(TelnetSettings.LineEnding.cr)
                                Text(verbatim: "LF").tag(TelnetSettings.LineEnding.lf)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        if profile.telnet.mode == .raw {
                            SettingsDivider()

                            SettingsToggleRow(isOn: $profile.telnet.localEcho, title: "Local echo")
                        }

                        SettingsHelpText("Changes apply the next time you connect.")
                    }
                    .padding(4)
                } label: {
                    Text("Connection")
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        TagEditor(tags: $profile.tags)

                        TextField("Notes", text: $profile.notes, axis: .vertical)
                            .lineLimit(3...6)
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(4)
                } label: {
                    Text("Notes")
                }

                HStack {
                    Spacer()

                    Button(role: .destructive) {
                        deleteAction()
                    } label: {
                        Label("Delete Server", systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 10)
            .padding(.bottom, 22)
            .frame(maxWidth: 620, alignment: .leading)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.displayName)
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(1)

                Text(profile.telnet.mode == .telnet ? "Telnet Server" : "Raw TCP")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                connectAction(profile)
            } label: {
                ConnectButtonLabel(systemImage: "network")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canConnect)
            .help(canConnect ? "Connect to server" : "Enter a host to connect")
        }
    }

    /// Typed values are clamped; the Stepper bounds only its buttons.
    private var port: Binding<Int> {
        Binding(
            get: { profile.telnet.port },
            set: { profile.telnet.port = min(max($0, 1), 65535) }
        )
    }
}
