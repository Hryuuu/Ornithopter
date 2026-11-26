//
//  ProfileStore.swift
//  Ornithopter
//

import Combine
import Foundation

@MainActor
final class ProfileStore: ObservableObject {
    /// Every window must share one store: each save writes the whole array, so
    /// separate instances would overwrite each other's edits.
    static let shared = ProfileStore()

    @Published var profiles: [ServerProfile] {
        didSet {
            save()
        }
    }

    private let storageKey: String
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, storageKey: String = "ornithopter.serverProfiles") {
        self.defaults = defaults
        self.storageKey = storageKey
        guard let data = defaults.data(forKey: storageKey) else {
            profiles = []
            return
        }

        let decoded = Self.decodeProfiles(from: data)
        if decoded.hadUnreadableEntries {
            // Keep the original bytes before the next save replaces them.
            let backupKey = "\(storageKey).unreadable-\(Int(Date().timeIntervalSince1970))"
            defaults.set(data, forKey: backupKey)
        }
        profiles = decoded.profiles
    }

    private struct LossyProfile: Decodable {
        let value: ServerProfile?

        init(from decoder: Decoder) throws {
            value = try? ServerProfile(from: decoder)
        }
    }

    static func decodeProfiles(from data: Data) -> (profiles: [ServerProfile], hadUnreadableEntries: Bool) {
        guard let entries = try? JSONDecoder().decode([LossyProfile].self, from: data) else {
            return ([], true)
        }

        let profiles = entries.compactMap(\.value)
        return (profiles, profiles.count != entries.count)
    }

    func addProfile() -> ServerProfile {
        let defaultIdentityFile = defaults
            .string(forKey: "defaultIdentityFile")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? AppPreferenceDefaults.defaultIdentityFile

        let profile = ServerProfile(
            name: nextNewServerName(),
            host: "",
            username: "",
            identityFile: defaultIdentityFile,
            passwordAuthentication: true,
            savePasswordInKeychain: false,
            x11Forwarding: false
        )
        profiles.insert(profile, at: 0)
        return profile
    }

    func addSerialProfile(devicePath: String) -> ServerProfile {
        var settings = SerialSettings()
        settings.devicePath = devicePath
        let profile = ServerProfile(
            name: nextNewServerName(prefix: "New Serial Device"),
            host: "",
            username: "",
            kind: .serial,
            serial: settings
        )
        profiles.insert(profile, at: 0)
        return profile
    }

    func addTelnetProfile() -> ServerProfile {
        let profile = ServerProfile(
            name: nextNewServerName(prefix: "New Telnet Server"),
            host: "",
            username: "",
            kind: .telnet
        )
        profiles.insert(profile, at: 0)
        return profile
    }

    func update(_ profile: ServerProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }
        profiles[index] = profile
    }

    func delete(_ profile: ServerProfile) {
        SSHPasswordKeychain.deletePassword(for: profile)
        profiles.removeAll { $0.id == profile.id }
    }

    func markConnected(_ profile: ServerProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }

        profiles[index].lastConnectedAt = Date()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(profiles) else {
            return
        }
        defaults.set(data, forKey: storageKey)
    }

    private func nextNewServerName(prefix: String = "New Server") -> String {
        let usedNumbers = Set(profiles.compactMap { profile -> Int? in
            let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.hasPrefix(prefix) else {
                return nil
            }

            let suffix = name.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return Int(suffix)
        })

        var number = 1
        while usedNumbers.contains(number) {
            number += 1
        }
        return "\(prefix) \(number)"
    }
}
