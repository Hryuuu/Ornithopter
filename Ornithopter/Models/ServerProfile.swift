//
//  ServerProfile.swift
//  Ornithopter
//

import Foundation

struct ServerProfile: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var host: String
    var username: String
    var port: Int
    var identityFile: String
    var customIdentityFileEnabled: Bool
    var remotePath: String
    var passwordAuthentication: Bool
    var savePasswordInKeychain: Bool
    var x11Forwarding: Bool
    var x11TrustedForwarding: Bool
    var hideHiddenFiles: Bool
    var disableExplorer: Bool
    var lastConnectedAt: Date?
    var tags: [String]
    var notes: String
    var kind: ConnectionKind
    var serial: SerialSettings
    var telnet: TelnetSettings

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        username: String,
        port: Int = 22,
        identityFile: String = "",
        customIdentityFileEnabled: Bool? = nil,
        remotePath: String = "~",
        passwordAuthentication: Bool = false,
        savePasswordInKeychain: Bool = false,
        x11Forwarding: Bool = false,
        x11TrustedForwarding: Bool = false,
        hideHiddenFiles: Bool = false,
        disableExplorer: Bool = false,
        lastConnectedAt: Date? = nil,
        tags: [String] = [],
        notes: String = "",
        kind: ConnectionKind = .ssh,
        serial: SerialSettings = SerialSettings(),
        telnet: TelnetSettings = TelnetSettings()
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.username = username
        self.port = port
        self.identityFile = identityFile
        self.customIdentityFileEnabled = customIdentityFileEnabled ?? !identityFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.remotePath = remotePath
        self.passwordAuthentication = passwordAuthentication
        self.savePasswordInKeychain = savePasswordInKeychain
        self.x11Forwarding = x11Forwarding
        self.x11TrustedForwarding = x11TrustedForwarding
        self.hideHiddenFiles = hideHiddenFiles
        self.disableExplorer = disableExplorer
        self.lastConnectedAt = lastConnectedAt
        self.tags = tags
        self.notes = notes
        self.kind = kind
        self.serial = serial
        self.telnet = telnet
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case host
        case username
        case port
        case identityFile
        case customIdentityFileEnabled
        case remotePath
        case passwordAuthentication
        case savePasswordInKeychain
        case x11Forwarding
        case x11TrustedForwarding
        case hideHiddenFiles
        case disableExplorer
        case lastConnectedAt
        case tags
        case notes
        case kind
        case serial
        case telnet
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        username = try container.decode(String.self, forKey: .username)
        port = try container.decode(Int.self, forKey: .port)
        identityFile = try container.decodeIfPresent(String.self, forKey: .identityFile) ?? ""
        customIdentityFileEnabled = try container.decodeIfPresent(Bool.self, forKey: .customIdentityFileEnabled)
            ?? !identityFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        remotePath = try container.decodeIfPresent(String.self, forKey: .remotePath) ?? "~"
        passwordAuthentication = try container.decodeIfPresent(Bool.self, forKey: .passwordAuthentication) ?? false
        savePasswordInKeychain = try container.decodeIfPresent(Bool.self, forKey: .savePasswordInKeychain) ?? false
        x11Forwarding = try container.decodeIfPresent(Bool.self, forKey: .x11Forwarding) ?? false
        x11TrustedForwarding = try container.decodeIfPresent(Bool.self, forKey: .x11TrustedForwarding) ?? false
        hideHiddenFiles = try container.decodeIfPresent(Bool.self, forKey: .hideHiddenFiles) ?? false
        disableExplorer = try container.decodeIfPresent(Bool.self, forKey: .disableExplorer) ?? false
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        // Profiles saved before serial support are SSH profiles.
        kind = try container.decodeIfPresent(ConnectionKind.self, forKey: .kind) ?? .ssh
        serial = try container.decodeIfPresent(SerialSettings.self, forKey: .serial) ?? SerialSettings()
        telnet = try container.decodeIfPresent(TelnetSettings.self, forKey: .telnet) ?? TelnetSettings()
    }

    nonisolated var displayName: String {
        name.isEmpty ? host : name
    }

    /// Pasted values often carry stray whitespace, which ssh would treat as
    /// part of the host or user name.
    nonisolated var destination: String {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return username.isEmpty ? host : "\(username)@\(host)"
    }

    nonisolated var searchText: String {
        [
            name,
            host,
            username,
            tags.joined(separator: " "),
            notes,
            serial.devicePath,
            telnet.host
        ]
        .joined(separator: " ")
        .lowercased()
    }

}
