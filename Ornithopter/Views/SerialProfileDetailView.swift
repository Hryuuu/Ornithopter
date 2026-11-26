//
//  SerialProfileDetailView.swift
//  Ornithopter
//

import SwiftUI

/// Settings for a serial device profile. Separate from the SSH detail view;
/// none of the SSH options (host, keys, passwords, X11, files) apply here.
struct SerialProfileDetailView: View {
    @Binding var profile: ServerProfile
    let connectAction: (ServerProfile) -> Void
    let deleteAction: () -> Void
    @State private var devicePaths: [String] = []

    private var canConnect: Bool {
        !profile.serial.devicePath.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                GroupBox {
                    TextField("Name", text: $profile.name)
                        .textFieldStyle(.roundedBorder)
                        .padding(4)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        SerialSettingRow("Device") {
                            Picker("", selection: $profile.serial.devicePath) {
                                Text("Select a device").tag("")
                                ForEach(deviceChoices, id: \.self) { path in
                                    Text(verbatim: deviceLabel(path)).tag(path)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 280)

                            Button {
                                refreshDevices()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .help("Refresh devices")
                        }

                        SettingsHelpText("Use the cu.* device for your USB serial adapter. Plug it in and refresh if it is not listed.")
                    }
                    .padding(4)
                } label: {
                    Text("Device")
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        SerialSettingRow("Baud rate") {
                            TextField("", value: baudRate, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 100)

                            Menu {
                                ForEach(SerialSettings.commonBaudRates, id: \.self) { rate in
                                    Button {
                                        profile.serial.baudRate = rate
                                    } label: {
                                        Text(verbatim: "\(rate)")
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Common baud rates")
                        }

                        SettingsDivider()

                        SerialSettingRow("Data bits") {
                            Picker("", selection: $profile.serial.dataBits) {
                                ForEach([5, 6, 7, 8], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        SettingsDivider()

                        SerialSettingRow("Parity") {
                            Picker("", selection: $profile.serial.parity) {
                                Text("None").tag(SerialSettings.Parity.none)
                                Text("Even").tag(SerialSettings.Parity.even)
                                Text("Odd").tag(SerialSettings.Parity.odd)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        SettingsDivider()

                        SerialSettingRow("Stop bits") {
                            Picker("", selection: $profile.serial.stopBits) {
                                Text(verbatim: "1").tag(1)
                                Text(verbatim: "2").tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        SettingsDivider()

                        SerialSettingRow("Flow control") {
                            Picker("", selection: $profile.serial.flowControl) {
                                Text("None").tag(SerialSettings.FlowControl.none)
                                Text(verbatim: "RTS/CTS").tag(SerialSettings.FlowControl.hardware)
                                Text(verbatim: "XON/XOFF").tag(SerialSettings.FlowControl.software)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    .padding(4)
                } label: {
                    Text("Line Settings")
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        SerialSettingRow("Return key sends") {
                            Picker("", selection: $profile.serial.lineEnding) {
                                Text(verbatim: "CR").tag(SerialSettings.LineEnding.cr)
                                Text(verbatim: "LF").tag(SerialSettings.LineEnding.lf)
                                Text(verbatim: "CR+LF").tag(SerialSettings.LineEnding.crlf)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        SettingsDivider()

                        SettingsToggleRow(isOn: $profile.serial.localEcho, title: "Local echo")

                        SettingsHelpText("Turn on local echo if typed characters do not appear. Changes apply the next time you connect.")
                    }
                    .padding(4)
                } label: {
                    Text("Terminal")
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
        .onAppear(perform: refreshDevices)
        .onChange(of: profile.id) { _, _ in refreshDevices() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.displayName)
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(1)

                Text("Serial Device")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                connectAction(profile)
            } label: {
                Label("Connect", systemImage: "cable.connector")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canConnect)
            .help(canConnect ? "Open the serial device" : "Select a device to connect")
        }
    }

    /// Present devices plus the saved one, even when it is unplugged.
    private var deviceChoices: [String] {
        let saved = profile.serial.devicePath
        guard !saved.isEmpty, !devicePaths.contains(saved) else { return devicePaths }
        return [saved] + devicePaths
    }

    private func deviceLabel(_ path: String) -> String {
        devicePaths.contains(path)
            ? path
            : path + " " + NSLocalizedString("(not connected)", comment: "Serial device that is not plugged in")
    }

    private var baudRate: Binding<Int> {
        Binding(
            get: { profile.serial.baudRate },
            set: { profile.serial.baudRate = min(max($0, 50), 12_000_000) }
        )
    }

    private func refreshDevices() {
        devicePaths = SerialDeviceList.devicePaths()
    }
}

private struct SerialSettingRow<Content: View>: View {
    let title: LocalizedStringKey
    let content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)

            Spacer()

            content
        }
        .frame(minHeight: 24)
    }
}
