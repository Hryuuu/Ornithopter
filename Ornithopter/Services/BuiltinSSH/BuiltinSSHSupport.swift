//
//  BuiltinSSHSupport.swift
//  Ornithopter
//

import AppKit
import Darwin
import Foundation

/// Prepares the credentials for a connection, asking for key passphrases as needed.
enum BuiltinSSHAuthentication {
    static func credentials(for profile: ServerProfile, password: String?) -> Result<[BuiltinSSHConnection.Credential], BuiltinSSHSetupError> {
        if profile.passwordAuthentication {
            guard let password, !password.isEmpty else {
                return .failure(BuiltinSSHSetupError(message: "No password was entered."))
            }
            return .success([.password(password)])
        }

        let home = realHomeDirectory()
        let configured = profile.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let paths = configured.isEmpty
            ? SSHPrivateKeyLoader.defaultIdentityPaths(home: home).filter { FileManager.default.fileExists(atPath: $0) }
            : [expandHome(configured, home: home)]

        // Like ssh: agent identities first, then key files.
        var credentials: [BuiltinSSHConnection.Credential] = [.agent]
        var errors: [String] = []
        for path in paths {
            switch loadKey(at: path) {
            case .success(let credential): credentials.append(credential)
            case .failure(let error): errors.append(error.message)
            case nil: break // The passphrase prompt was cancelled.
            }
        }

        if credentials.count == 1, let error = errors.first,
           ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] == nil {
            return .failure(BuiltinSSHSetupError(message: error))
        }
        return .success(credentials)
    }

    private static func loadKey(at path: String) -> Result<BuiltinSSHConnection.Credential, BuiltinSSHSetupError>? {
        guard let contents = FileManager.default.contents(atPath: path) else {
            return .failure(BuiltinSSHSetupError(message: "Cannot read private key \(path)."))
        }

        let name = (path as NSString).abbreviatingWithTildeInPath
        var passphrase: String?
        let text = String(decoding: contents, as: UTF8.self)
        if SSHPrivateKeyLoader.info(ofKeyText: text)?.isEncrypted == true {
            guard let result = SSHPasswordPrompter.requestPassword(
                title: NSLocalizedString("Key Passphrase", comment: "Private key passphrase prompt title"),
                message: String(format: NSLocalizedString("Enter the passphrase for %@.", comment: "Private key passphrase prompt message"), name),
                confirmTitle: NSLocalizedString("Continue", comment: "Continue button"),
                allowSaving: false,
                saveByDefault: false
            ) else {
                return nil
            }
            passphrase = result.password
        }
        return .success(.privateKey(name: name, contents: contents, passphrase: passphrase))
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
    static func verify(host: String, port: Int, keyType: String, keyBase64: String, completion: @escaping (Bool) -> Void) {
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
