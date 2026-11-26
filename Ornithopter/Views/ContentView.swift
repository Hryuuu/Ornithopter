//
//  ContentView.swift
//  Ornithopter
//

import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject private var store = ProfileStore.shared
    @State private var selection: ServerProfile.ID?
    @State private var searchText = ""
    @State private var scrollTarget: ServerProfile.ID?

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The list shows the user's own order (drag to rearrange).
    private var filteredProfiles: [ServerProfile] {
        let query = searchQuery
        return query.isEmpty ? store.profiles : store.profiles.filter { profile in
            profile.searchText.contains(query)
        }
    }

    /// Looks the profile up by ID on every access. An index captured here
    /// would point at another profile (or past the end) after a deletion.
    private var selectedProfile: Binding<ServerProfile>? {
        guard let selection,
              let current = store.profiles.first(where: { $0.id == selection }) else {
            return nil
        }

        let store = store
        return Binding(
            get: { store.profiles.first { $0.id == selection } ?? current },
            set: { newValue in
                guard let index = store.profiles.firstIndex(where: { $0.id == selection }) else {
                    return
                }
                store.profiles[index] = newValue
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                ServerListHeader(
                    searchText: $searchText,
                    onSubmit: connectFromSearch
                )

                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(filteredProfiles) { profile in
                            ServerRow(profile: profile)
                                .tag(profile.id)
                                .id(profile.id)
                        }
                        // Reordering a filtered subset has no clear meaning.
                        .onMove(perform: moveAction)
                    }
                    .listStyle(.sidebar)
                    .contextMenu(forSelectionType: ServerProfile.ID.self) { ids in
                        if let profile = profile(for: ids) {
                            // Text only, like the file explorer's context menu.
                            Button("Connect") {
                                connect(profile)
                            }
                            .disabled(!canConnect(profile))

                            Divider()

                            Button("Delete Server", role: .destructive) {
                                confirmAndDelete(profile)
                            }
                        }
                    } primaryAction: { ids in
                        // Return or double-click on a server row.
                        guard let profile = profile(for: ids) else { return }
                        connectIfPossible(profile)
                    }
                    .onChange(of: scrollTarget) { _, target in
                        guard let target else {
                            return
                        }

                        DispatchQueue.main.async {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                proxy.scrollTo(target, anchor: .top)
                            }
                        }
                    }
                    .onChange(of: searchText) { _, _ in
                        guard let firstResult = filteredProfiles.first?.id else {
                            return
                        }

                        DispatchQueue.main.async {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                proxy.scrollTo(firstResult, anchor: .top)
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320)
        } detail: {
            if let selectedProfile {
                switch selectedProfile.wrappedValue.kind {
                case .serial:
                    SerialProfileDetailView(
                        profile: selectedProfile,
                        connectAction: connect,
                        deleteAction: { confirmAndDelete(selectedProfile.wrappedValue) }
                    )
                case .telnet:
                    TelnetProfileDetailView(
                        profile: selectedProfile,
                        connectAction: connect,
                        deleteAction: { confirmAndDelete(selectedProfile.wrappedValue) }
                    )
                case .ssh:
                    ServerDetailView(
                        profile: selectedProfile,
                        connectAction: connect,
                        deleteAction: { confirmAndDelete(selectedProfile.wrappedValue) }
                    )
                }
            } else {
                EmptySelectionView(addSSH: addProfile, addSerial: addSerialProfile, addTelnet: addTelnetProfile)
            }
        }
        .frame(minWidth: 760, minHeight: 460)
        .background(
            WindowSizeConfigurator(
                initialWidth: 780,
                initialHeight: 700,
                minimumWidth: 760,
                minimumHeight: 460
            )
        )
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    Button("SSH Server", action: addProfile)
                    Button("Telnet Server", action: addTelnetProfile)
                    Button("Serial Device", action: addSerialProfile)
                } label: {
                    Image(systemName: "plus")
                }
                .help("Add server")
            }
        }
        .onAppear {
            if selection == nil {
                selection = filteredProfiles.first?.id
            }
        }
    }

    private var moveAction: ((IndexSet, Int) -> Void)? {
        guard searchQuery.isEmpty else { return nil }
        return { source, destination in moveProfiles(from: source, to: destination) }
    }

    private func moveProfiles(from source: IndexSet, to destination: Int) {
        store.profiles.move(fromOffsets: source, toOffset: destination)
    }

    private func addProfile() {
        let profile = store.addProfile()
        searchText = ""
        selection = profile.id
        scrollTarget = profile.id
    }

    private func addTelnetProfile() {
        let profile = store.addTelnetProfile()
        searchText = ""
        selection = profile.id
        scrollTarget = profile.id
    }

    private func addSerialProfile() {
        // Preselect a USB serial adapter when one is plugged in.
        let devicePath = SerialDeviceList.devicePaths().first { $0.localizedCaseInsensitiveContains("usb") } ?? ""
        let profile = store.addSerialProfile(devicePath: devicePath)
        searchText = ""
        selection = profile.id
        scrollTarget = profile.id
    }

    private func profile(for ids: Set<ServerProfile.ID>) -> ServerProfile? {
        guard ids.count == 1, let id = ids.first else { return nil }
        return store.profiles.first { $0.id == id }
    }

    private func canConnect(_ profile: ServerProfile) -> Bool {
        switch profile.kind {
        case .serial: return !profile.serial.devicePath.isEmpty
        case .telnet: return !profile.telnet.trimmedHost.isEmpty
        case .ssh: break
        }
        return !profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connectIfPossible(_ profile: ServerProfile) {
        guard canConnect(profile) else {
            NSSound.beep()
            return
        }
        connect(profile)
    }

    /// Return in the search field connects to the selected server, or to the
    /// first match when the selection is filtered out.
    private func connectFromSearch() {
        let matches = filteredProfiles
        guard let profile = matches.first(where: { $0.id == selection }) ?? matches.first else {
            NSSound.beep()
            return
        }
        selection = profile.id
        connectIfPossible(profile)
    }

    private func confirmAndDelete(_ profile: ServerProfile) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: NSLocalizedString("Delete %@?", comment: "Delete server confirmation title"), profile.displayName)
        alert.informativeText = NSLocalizedString("This server profile will be removed from Ornithopter.", comment: "Delete server confirmation message")
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: "Delete confirmation button"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel button"))

        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        let wasSelected = selection == profile.id
        store.delete(profile)
        if wasSelected {
            selection = filteredProfiles.first?.id
        }
    }

    private func connect(_ profile: ServerProfile) {
        if profile.kind == .serial || profile.kind == .telnet {
            DirectTerminalWindowManager.open(profile: profile)
            store.markConnected(profile)
            return
        }

        if SSHSessionWindowManager.open(profile: profile, keychainSavingEnabled: enableKeychainSaving) {
            store.markConnected(profile)
        }
    }

    private func enableKeychainSaving(for profileID: ServerProfile.ID) {
        guard let index = store.profiles.firstIndex(where: { $0.id == profileID }) else {
            return
        }

        store.profiles[index].savePasswordInKeychain = true
    }
}

private struct WindowSizeConfigurator: NSViewRepresentable {
    let initialWidth: CGFloat
    let initialHeight: CGFloat
    let minimumWidth: CGFloat
    let minimumHeight: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        configureWindow(for: view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configureWindow(for: nsView, context: context)
    }

    private func configureWindow(for view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else {
                return
            }

            let minimumSize = NSSize(width: minimumWidth, height: minimumHeight)
            window.minSize = minimumSize

            guard !context.coordinator.didSetInitialSize else {
                return
            }

            context.coordinator.didSetInitialSize = true
            window.setContentSize(NSSize(width: initialWidth, height: initialHeight))
        }
    }

    final class Coordinator {
        var didSetInitialSize = false
    }
}

private struct ServerListHeader: View {
    @Binding var searchText: String
    let onSubmit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search servers", text: $searchText)
                    .textFieldStyle(.plain)
                    .onSubmit(onSubmit)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(16)
    }
}

private struct ServerRow: View {
    let profile: ServerProfile

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(profile.displayName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .layoutPriority(1)

                Spacer(minLength: 8)

                Text(verbatim: connectionSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 150, alignment: .trailing)
            }

            if !profile.tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(profile.tags.prefix(3), id: \.self) { tag in
                        Text(tag)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.tertiary, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var connectionSummary: String {
        if profile.kind == .serial {
            return profile.serial.devicePath.isEmpty
                ? NSLocalizedString("Device not set", comment: "")
                : "\(profile.serial.deviceName) · \(profile.serial.baudRate)"
        }
        if profile.kind == .telnet {
            return profile.telnet.trimmedHost.isEmpty
                ? NSLocalizedString("Host not set", comment: "")
                : profile.telnet.address
        }
        return profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? NSLocalizedString("Host not set", comment: "")
            : profile.destination
    }
}

private struct ServerDetailView: View {
    @Binding var profile: ServerProfile
    let connectAction: (ServerProfile) -> Void
    let deleteAction: () -> Void
    @State private var hasStoredKeychainPassword = false
    @State private var authenticationUsesPassword = true

    private struct PasswordIdentity: Equatable {
        let profileID: ServerProfile.ID
        let host: String
        let username: String
        let port: Int
    }

    private var canConnect: Bool {
        !profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSaveKeychainPassword: Bool {
        profile.passwordAuthentication &&
        profile.savePasswordInKeychain &&
        canConnect
    }

    private var showsFileBrowser: Binding<Bool> {
        Binding(
            get: { !profile.disableExplorer },
            set: { profile.disableExplorer = !$0 }
        )
    }

    /// The Stepper bounds only its buttons; typed values are clamped too.
    private var clampedPort: Binding<Int> {
        Binding(
            get: { profile.port },
            set: { profile.port = min(max($0, 1), 65535) }
        )
    }

    private var passwordIdentity: PasswordIdentity {
        PasswordIdentity(
            profileID: profile.id,
            host: profile.host,
            username: profile.username,
            port: profile.port
        )
    }

    private func discardSavedPassword() {
        SSHPasswordKeychain.deletePassword(for: profile)
        hasStoredKeychainPassword = false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHeader(profile: profile, canConnect: canConnect, connectAction: connectAction)

                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Name", text: $profile.name)
                        TextField("Host", text: $profile.host)

                        HStack {
                            TextField("Username", text: $profile.username)
                            Stepper(value: $profile.port, in: 1...65535) {
                                TextField("Port", value: clampedPort, format: .number)
                                    .frame(width: 96)
                            }
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(4)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 12) {
                            Text("Authentication")

                            Spacer()

                            Picker("", selection: $authenticationUsesPassword) {
                                Text("Password").tag(true)
                                Text("SSH key").tag(false)
                            }
                            .pickerStyle(.segmented)
                            .fixedSize()
                            .labelsHidden()
                        }

                        SettingsDivider()

                        if profile.passwordAuthentication {
                            SettingsToggleRow(isOn: $profile.savePasswordInKeychain, title: "Save password in Keychain")

                            SettingsDivider()

                            HStack(alignment: .center, spacing: 12) {
                                SettingsHelpText(hasStoredKeychainPassword ? "Password is saved in Keychain." : "Password is not saved in Keychain.")

                                Spacer()

                                Button {
                                    if SSHPasswordPrompter.updateKeychainPassword(for: profile) {
                                        hasStoredKeychainPassword = true
                                    }
                                } label: {
                                    Text(hasStoredKeychainPassword ? "Edit..." : "Set...")
                                }
                                .controlSize(.small)
                                .font(.caption)
                                .disabled(!canSaveKeychainPassword)
                                .help(canConnect ? "Save or update the password for this server." : "Enter a host and username first.")
                            }
                        }

                        if !profile.passwordAuthentication {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Private key file path", text: $profile.identityFile)
                                    .textFieldStyle(.roundedBorder)

                                SettingsHelpText("If a path is entered, Ornithopter uses that private key. If empty, SSH uses keys from the default folder.")
                            }
                        }

                        SettingsDivider()

                        SettingsToggleRow(isOn: $profile.x11Forwarding, title: "X11 forwarding")

                        if profile.x11Forwarding {
                            SettingsDivider()

                            SettingsToggleRow(isOn: $profile.x11TrustedForwarding, title: "Trusted forwarding (-Y)")
                                .help("Off uses -X. On uses -Y.")
                        }

                        SettingsDivider()

                        SettingsToggleRow(isOn: $profile.hideHiddenFiles, title: "Hide hidden files")

                        SettingsDivider()

                        SettingsToggleRow(isOn: showsFileBrowser, title: "Show file browser")
                    }
                    .padding(4)
                } label: {
                    Text("Options")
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
        .onAppear {
            authenticationUsesPassword = profile.passwordAuthentication
            refreshKeychainState()
        }
        .onChange(of: profile.id) { _, _ in
            authenticationUsesPassword = profile.passwordAuthentication
            refreshKeychainState()
        }
        .onChange(of: profile.passwordAuthentication) { _, value in
            guard authenticationUsesPassword != value else {
                if !value, profile.savePasswordInKeychain {
                    DispatchQueue.main.async {
                        profile.savePasswordInKeychain = false
                    }
                }
                if !value {
                    discardSavedPassword()
                }
                return
            }

            authenticationUsesPassword = value
            if !value, profile.savePasswordInKeychain {
                DispatchQueue.main.async {
                    profile.savePasswordInKeychain = false
                }
            }
            if !value {
                discardSavedPassword()
            }
        }
        .onChange(of: authenticationUsesPassword) { _, value in
            guard profile.passwordAuthentication != value else {
                return
            }

            DispatchQueue.main.async {
                profile.passwordAuthentication = value
            }
        }
        .onChange(of: profile.savePasswordInKeychain) { _, value in
            if !value {
                discardSavedPassword()
            }
            refreshKeychainState()
        }
        .onChange(of: passwordIdentity) { oldValue, newValue in
            guard oldValue.profileID == newValue.profileID else {
                return
            }

            discardSavedPassword()
        }
        .onReceive(NotificationCenter.default.publisher(for: .ornithopterSavedSSHPasswordsDidChange)) { _ in
            refreshKeychainState()
        }
    }

    private func refreshKeychainState() {
        guard canConnect else {
            hasStoredKeychainPassword = false
            return
        }

        hasStoredKeychainPassword = SSHPasswordKeychain.hasPassword(for: profile)
    }
}

struct SettingsDivider: View {
    var body: some View {
        Divider()
            .opacity(0.65)
    }
}

struct SettingsHelpText: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsToggleRow: View {
    @Binding var isOn: Bool
    let title: LocalizedStringKey

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)

            Spacer()

            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .frame(minHeight: 24, alignment: .center)
    }
}

private struct DetailHeader: View {
    let profile: ServerProfile
    let canConnect: Bool
    let connectAction: (ServerProfile) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.displayName)
                        .font(.largeTitle.weight(.semibold))
                        .lineLimit(1)

                    Text("SSH Server")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    connectAction(profile)
                } label: {
                    ConnectButtonLabel(systemImage: "terminal")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canConnect)
                .help(canConnect ? "Connect to server" : "Enter host and username to connect")
            }
        }
    }
}

/// The Connect button's label on every profile screen. The icon differs per
/// connection type, so its box is fixed: the button is the same size for
/// every type and fits each language's text.
struct ConnectButtonLabel: View {
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .frame(width: 24, height: 20)
            Text("Connect")
        }
        .font(.title3.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct TagEditor: View {
    private let maxTagLength = 18
    private let maxTagCount = 5
    @Binding var tags: [String]
    @State private var tagText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Add tag", text: limitedTagText)
                    .onSubmit(addTag)
                    .disabled(tags.count >= maxTagCount)

                Button(action: addTag) {
                    Image(systemName: "plus")
                }
                .disabled(!canAddTag)
                .help("Add tag")
            }

            if !tags.isEmpty {
                HStack(spacing: 8) {
                    ForEach(tags, id: \.self) { tag in
                        HStack(spacing: 5) {
                            Text(tag)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Button {
                                tags.removeAll { $0 == tag }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: 132, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                        }
                    }
                }
            }
        }
    }

    private var limitedTagText: Binding<String> {
        Binding(
            get: { tagText },
            set: { tagText = String($0.prefix(maxTagLength)) }
        )
    }

    private var normalizedTag: String {
        String(tagText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxTagLength))
    }

    private var canAddTag: Bool {
        !normalizedTag.isEmpty &&
        !tags.contains(normalizedTag) &&
        tags.count < maxTagCount
    }

    private func addTag() {
        let tag = normalizedTag
        guard canAddTag else {
            tagText = ""
            return
        }
        tags.append(tag)
        tagText = ""
    }
}

private struct EmptySelectionView: View {
    let addSSH: () -> Void
    let addSerial: () -> Void
    let addTelnet: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Server Selected", systemImage: "server.rack")
        } description: {
            Text("Create or select a saved SSH profile.")
        } actions: {
            Menu {
                Button("SSH Server", action: addSSH)
                Button("Telnet Server", action: addTelnet)
                Button("Serial Device", action: addSerial)
            } label: {
                Label("Add Server", systemImage: "plus")
            }
            .fixedSize()
        }
    }
}

private struct FlowLayout<Data: RandomAccessCollection, Content: View>: View where Data.Element: Hashable {
    let items: Data
    let content: (Data.Element) -> Content

    init(items: Data, @ViewBuilder content: @escaping (Data.Element) -> Content) {
        self.items = items
        self.content = content
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(Array(items), id: \.self) { item in
                content(item)
            }
        }
    }
}
