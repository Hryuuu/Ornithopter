//
//  BuiltinSSHSupport.swift
//  Ornithopter
//

import AppKit
import Darwin
import Foundation
import NIOSSH

/// The experimental in-app SSH client. Off by default; X11 sessions always
/// use /usr/bin/ssh because the built-in client does not forward X11.
enum BuiltinSSHSettings {
    static let defaultsKey = "useBuiltinSSHClient"

    static func shouldUse(for profile: ServerProfile) -> Bool {
        UserDefaults.standard.bool(forKey: defaultsKey) && !profile.x11Forwarding
    }
}

/// Prepares authentication offers, asking for key passphrases as needed.
enum BuiltinSSHAuthentication {
    static func offers(for profile: ServerProfile, password: String?) -> Result<[NIOSSHUserAuthenticationOffer.Offer], BuiltinSSHSetupError> {
        if profile.passwordAuthentication {
            guard let password, !password.isEmpty else {
                return .failure(BuiltinSSHSetupError(message: "No password was entered."))
            }
            return .success([.password(.init(password: password))])
        }

        let home = realHomeDirectory()
        let configured = profile.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let paths = configured.isEmpty
            ? SSHPrivateKeyLoader.defaultIdentityPaths(home: home).filter { FileManager.default.fileExists(atPath: $0) }
            : [expandHome(configured, home: home)]

        var offers: [NIOSSHUserAuthenticationOffer.Offer] = []
        var errors: [String] = []
        for path in paths {
            switch loadKey(at: path) {
            case .success(let key): offers.append(.privateKey(.init(privateKey: key)))
            case .failure(let error): errors.append(error.message)
            case nil: break // The passphrase prompt was cancelled.
            }
        }

        if offers.isEmpty {
            let message = errors.first ?? (paths.isEmpty
                ? "No private key found. Set a key file for this server or create ~/.ssh/id_ed25519."
                : "No private key was loaded.")
            return .failure(BuiltinSSHSetupError(message: message))
        }
        return .success(offers)
    }

    private static func loadKey(at path: String) -> Result<NIOSSHPrivateKey, BuiltinSSHSetupError>? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .failure(BuiltinSSHSetupError(message: "Cannot read private key \(path)."))
        }

        var passphrase: String?
        if SSHPrivateKeyLoader.info(ofKeyText: text)?.isEncrypted == true {
            guard let result = SSHPasswordPrompter.requestPassword(
                title: NSLocalizedString("Key Passphrase", comment: "Private key passphrase prompt title"),
                message: String(format: NSLocalizedString("Enter the passphrase for %@.", comment: "Private key passphrase prompt message"), (path as NSString).abbreviatingWithTildeInPath),
                confirmTitle: NSLocalizedString("Continue", comment: "Continue button"),
                allowSaving: false,
                saveByDefault: false
            ) else {
                return nil
            }
            passphrase = result.password
        }

        do {
            return .success(try SSHPrivateKeyLoader.load(path: path, passphrase: passphrase))
        } catch {
            return .failure(BuiltinSSHSetupError(message: error.localizedDescription))
        }
    }

    private static func expandHome(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }

    private static func realHomeDirectory() -> String {
        guard let passwd = getpwuid(getuid()), let home = passwd.pointee.pw_dir else {
            return NSHomeDirectory()
        }
        return String(cString: home)
    }
}

struct BuiltinSSHSetupError: Error {
    let message: String
}

/// Checks a server key against known_hosts, asking before trusting a new one.
enum BuiltinSSHHostKeyVerifier {
    static func verify(host: String, port: Int, key: NIOSSHPublicKey, completion: @escaping (Bool) -> Void) {
        let parts = String(openSSHPublicKey: key).split(separator: " ")
        guard parts.count >= 2 else {
            completion(false)
            return
        }

        let keyType = String(parts[0])
        let keyBase64 = String(parts[1])
        switch SSHKnownHosts.status(host: host, port: port, keyType: keyType, keyBase64: keyBase64) {
        case .trusted:
            completion(true)
        case .changed:
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = NSLocalizedString("Host Key Changed", comment: "Host key mismatch alert title")
            alert.informativeText = String(
                format: NSLocalizedString("The key for %@ does not match the one saved in ~/.ssh/known_hosts. The server may have been reinstalled, or someone may be intercepting the connection. Remove the old key from known_hosts to connect.", comment: "Host key mismatch alert message"),
                SSHKnownHosts.hostName(host: host, port: port)
            )
            alert.addButton(withTitle: NSLocalizedString("OK", comment: "OK button"))
            alert.runModal()
            completion(false)
        case .unknown:
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = NSLocalizedString("Verify Server Identity", comment: "")
            alert.informativeText = String(
                format: NSLocalizedString("The authenticity of %@ can't be established.\n\n%@ key fingerprint:\n%@\n\nTrusting it saves the key to ~/.ssh/known_hosts.", comment: "Unknown host key alert message"),
                SSHKnownHosts.hostName(host: host, port: port),
                keyType,
                SSHKnownHosts.fingerprint(keyBase64: keyBase64) ?? keyBase64
            )
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Trust and Connect", comment: ""))
            guard alert.runModal() == .alertSecondButtonReturn else {
                completion(false)
                return
            }
            try? SSHKnownHosts.append(host: host, port: port, keyType: keyType, keyBase64: keyBase64)
            completion(true)
        }
    }
}
