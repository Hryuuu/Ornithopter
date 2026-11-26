//
//  SSHPrivateKeyLoader.swift
//  Ornithopter
//

import Foundation

/// Reads just enough of a private key file to know whether it needs a
/// passphrase. libssh2 itself parses the key.
nonisolated enum SSHPrivateKeyLoader {
    struct KeyFileInfo: Equatable {
        /// For example `ssh-ed25519`, or nil for PEM keys.
        var keyType: String?
        var isEncrypted: Bool
    }

    /// Default identities ssh tries when no key file is set, in ssh's order.
    static func defaultIdentityPaths(home: String) -> [String] {
        ["id_rsa", "id_ecdsa", "id_ed25519"].map { "\(home)/.ssh/\($0)" }
    }

    static func info(ofKeyText text: String) -> KeyFileInfo? {
        if text.contains("-----BEGIN") && text.contains("PRIVATE KEY-----") && !text.contains("OPENSSH PRIVATE KEY") {
            // PEM: legacy encryption is marked by a Proc-Type header or PKCS#8 "ENCRYPTED".
            return KeyFileInfo(keyType: nil, isEncrypted: text.contains("ENCRYPTED"))
        }

        guard let blob = openSSHBlob(text) else { return nil }
        var reader = Reader(blob)
        let magic = Array("openssh-key-v1".utf8) + [0]
        guard reader.read(count: magic.count) == magic,
              let cipher = reader.readString(),
              reader.readString() != nil,          // KDF name
              reader.readStringBytes() != nil,     // KDF options: binary salt and rounds
              reader.readUInt32() == 1,            // number of keys
              let publicKey = reader.readStringBytes() else {
            return nil
        }

        var publicReader = Reader(publicKey)
        return KeyFileInfo(keyType: publicReader.readString(), isEncrypted: cipher != "none")
    }

    private static func openSSHBlob(_ text: String) -> [UInt8]? {
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let end = "-----END OPENSSH PRIVATE KEY-----"
        guard let start = text.range(of: begin), let finish = text.range(of: end, range: start.upperBound..<text.endIndex) else {
            return nil
        }

        let body = text[start.upperBound..<finish.lowerBound].filter { !$0.isWhitespace }
        return Data(base64Encoded: String(body)).map(Array.init)
    }

    private struct Reader {
        private let bytes: [UInt8]
        private var offset = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func read(count: Int) -> [UInt8]? {
            guard count >= 0, offset + count <= bytes.count else { return nil }
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }

        mutating func readUInt32() -> UInt32? {
            read(count: 4).map { $0.reduce(0) { $0 << 8 | UInt32($1) } }
        }

        mutating func readStringBytes() -> [UInt8]? {
            readUInt32().flatMap { read(count: Int($0)) }
        }

        mutating func readString() -> String? {
            readStringBytes().flatMap { String(bytes: $0, encoding: .utf8) }
        }
    }
}
