//
//  SSHKnownHosts.swift
//  Ornithopter
//

import CryptoKit
import Darwin
import Foundation

/// Reads and appends OpenSSH known_hosts files, so the built-in client trusts
/// the same servers as /usr/bin/ssh and records new ones where ssh looks.
nonisolated enum SSHKnownHosts {
    enum Status: Equatable {
        case trusted
        case unknown
        /// The host is listed with a different key of the same type, or the key is revoked.
        case changed
    }

    static var userFileURL: URL {
        URL(fileURLWithPath: realHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".ssh/known_hosts")
    }

    static let systemFileURL = URL(fileURLWithPath: "/etc/ssh/ssh_known_hosts")

    /// The name known_hosts uses for a host: bare on port 22, `[host]:port` otherwise.
    static func hostName(host: String, port: Int) -> String {
        let host = host.lowercased()
        return port == 22 ? host : "[\(host)]:\(port)"
    }

    static func status(host: String, port: Int, keyType: String, keyBase64: String) -> Status {
        let contents = [userFileURL, systemFileURL].compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        return status(host: host, port: port, keyType: keyType, keyBase64: keyBase64, contents: contents)
    }

    static func status(host: String, port: Int, keyType: String, keyBase64: String, contents: [String]) -> Status {
        let name = hostName(host: host, port: port)
        var sawDifferentKey = false

        for text in contents {
            for line in text.split(whereSeparator: \.isNewline) {
                guard let entry = Entry(line: line), entry.matches(name) else {
                    continue
                }

                switch entry.marker {
                case "@revoked":
                    if entry.keyBase64 == keyBase64 { return .changed }
                case nil:
                    if entry.keyType == keyType {
                        if entry.keyBase64 == keyBase64 { return .trusted }
                        sawDifferentKey = true
                    }
                default:
                    continue // @cert-authority: certificates are not supported.
                }
            }
        }

        return sawDifferentKey ? .changed : .unknown
    }

    /// Key types listed for a host, in file order, so the client can ask for those first.
    static func keyTypes(host: String, port: Int) -> [String] {
        let contents = [userFileURL, systemFileURL].compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        return keyTypes(host: host, port: port, contents: contents)
    }

    static func keyTypes(host: String, port: Int, contents: [String]) -> [String] {
        let name = hostName(host: host, port: port)
        var types: [String] = []
        for text in contents {
            for line in text.split(whereSeparator: \.isNewline) {
                guard let entry = Entry(line: line), entry.marker == nil, entry.matches(name), !types.contains(entry.keyType) else {
                    continue
                }
                types.append(entry.keyType)
            }
        }
        return types
    }

    static func entryLine(host: String, port: Int, keyType: String, keyBase64: String) -> String {
        "\(hostName(host: host, port: port)) \(keyType) \(keyBase64)"
    }

    /// Appends a trusted key to ~/.ssh/known_hosts, creating the file as ssh does.
    static func append(host: String, port: Int, keyType: String, keyBase64: String) throws {
        let url = userFileURL
        let directory = url.deletingLastPathComponent()
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        var line = entryLine(host: host, port: port, keyType: keyType, keyBase64: keyBase64) + "\n"
        if let existing = try? Data(contentsOf: url), let last = existing.last, last != UInt8(ascii: "\n") {
            line = "\n" + line
        }

        if manager.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } else {
            try Data(line.utf8).write(to: url)
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }
    }

    /// The `SHA256:...` fingerprint ssh prints for a key.
    static func fingerprint(keyBase64: String) -> String? {
        guard let blob = Data(base64Encoded: keyBase64) else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    private struct Entry {
        let marker: String?
        let hosts: [Substring]
        let keyType: String
        let keyBase64: String

        init?(line: Substring) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }

            var fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })[...]
            var marker: String?
            if let first = fields.first, first.hasPrefix("@") {
                marker = String(first)
                fields = fields.dropFirst()
            }

            guard fields.count >= 3 else { return nil }
            let values = Array(fields)
            self.marker = marker
            self.hosts = values[0].split(separator: ",")
            self.keyType = String(values[1])
            self.keyBase64 = String(values[2])
        }

        func matches(_ name: String) -> Bool {
            var matched = false
            for pattern in hosts {
                if pattern.hasPrefix("!") {
                    if Self.matches(name, pattern: pattern.dropFirst()) { return false }
                } else if Self.matches(name, pattern: pattern) {
                    matched = true
                }
            }
            return matched
        }

        private static func matches(_ name: String, pattern: Substring) -> Bool {
            if pattern.hasPrefix("|1|") {
                return matchesHashed(name, pattern: pattern)
            }

            let pattern = pattern.lowercased()
            if pattern.contains("*") || pattern.contains("?") {
                return fnmatch(pattern, name, 0) == 0
            }
            return pattern == name
        }

        /// `|1|salt|hash`, where hash is HMAC-SHA1 of the host name keyed by salt.
        private static func matchesHashed(_ name: String, pattern: Substring) -> Bool {
            let parts = pattern.split(separator: "|")
            guard parts.count == 3,
                  let salt = Data(base64Encoded: String(parts[1])),
                  let hash = Data(base64Encoded: String(parts[2])) else {
                return false
            }

            let code = HMAC<Insecure.SHA1>.authenticationCode(for: Data(name.utf8), using: SymmetricKey(data: salt))
            return Data(code) == hash
        }
    }

    private static func realHomeDirectory() -> String {
        guard let passwd = getpwuid(getuid()), let home = passwd.pointee.pw_dir else {
            return NSHomeDirectory()
        }
        return String(cString: home)
    }
}
