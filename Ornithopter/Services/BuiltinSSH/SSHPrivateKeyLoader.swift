//
//  SSHPrivateKeyLoader.swift
//  Ornithopter
//

import Citadel
import CryptoKit
import Foundation
import NIOSSH

/// Loads private key files for the built-in client: OpenSSH-format Ed25519
/// and RSA keys (optionally passphrase-protected), and unencrypted ECDSA keys
/// in OpenSSH or PEM format.
nonisolated enum SSHPrivateKeyLoader {
    enum LoadError: LocalizedError {
        case unreadable(String)
        case unsupported(String)
        case wrongPassphrase(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let path):
                return "Cannot read private key \(path)."
            case .unsupported(let path):
                return "Unsupported private key format: \(path). The built-in client supports Ed25519 and RSA keys, and ECDSA keys without a passphrase."
            case .wrongPassphrase(let path):
                return "Incorrect passphrase for \(path)."
            }
        }
    }

    struct KeyFileInfo: Equatable {
        /// For example `ssh-ed25519`, or nil for PEM keys.
        var keyType: String?
        var isEncrypted: Bool
    }

    /// Default identities ssh tries when no key file is set, in ssh's order.
    static func defaultIdentityPaths(home: String) -> [String] {
        ["id_ed25519", "id_ecdsa", "id_rsa"].map { "\(home)/.ssh/\($0)" }
    }

    static func info(ofKeyText text: String) -> KeyFileInfo? {
        if text.contains("-----BEGIN EC PRIVATE KEY-----") || text.contains("-----BEGIN PRIVATE KEY-----") {
            return KeyFileInfo(keyType: nil, isEncrypted: text.contains("ENCRYPTED"))
        }

        guard let container = OpenSSHContainer(text) else { return nil }
        var publicReader = Reader(container.publicKey)
        return KeyFileInfo(keyType: publicReader.readString(), isEncrypted: container.cipher != "none")
    }

    static func load(path: String, passphrase: String?) throws -> NIOSSHPrivateKey {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw LoadError.unreadable(path)
        }
        guard let info = info(ofKeyText: text) else {
            throw LoadError.unsupported(path)
        }

        let decryptionKey = passphrase.map { Data($0.utf8) }
        do {
            switch info.keyType {
            case "ssh-ed25519":
                return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: decryptionKey))
            case "ssh-rsa":
                BuiltinSSHAlgorithms.registerOnce()
                return NIOSSHPrivateKey(custom: try Insecure.RSA.PrivateKey(sshRsa: text, decryptionKey: decryptionKey))
            case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
                guard !info.isEncrypted, let key = openSSHECDSAKey(text) else { throw LoadError.unsupported(path) }
                return key
            case nil where !info.isEncrypted:
                return try pemECDSAKey(text) ?? { throw LoadError.unsupported(path) }()
            default:
                throw LoadError.unsupported(path)
            }
        } catch let error as LoadError {
            throw error
        } catch {
            // A wrong passphrase decrypts to garbage that fails the key's check bytes.
            throw info.isEncrypted ? LoadError.wrongPassphrase(path) : LoadError.unsupported(path)
        }
    }

    /// The unencrypted private section holds two matching check words, the key
    /// type, the curve name, the public point and the private scalar.
    private static func openSSHECDSAKey(_ text: String) -> NIOSSHPrivateKey? {
        guard let container = OpenSSHContainer(text), container.cipher == "none" else { return nil }
        var reader = Reader(container.privateSection)
        guard let check1 = reader.readUInt32(), check1 == reader.readUInt32(),
              let keyType = reader.readString(),
              reader.readString() != nil,
              let point = reader.readStringBytes(),
              let scalar = reader.readStringBytes() else {
            return nil
        }

        func raw(_ length: Int) -> Data? {
            let digits = scalar.drop(while: { $0 == 0 })
            guard digits.count <= length else { return nil }
            return Data(repeating: 0, count: length - digits.count) + digits
        }

        switch keyType {
        case "ecdsa-sha2-nistp256":
            guard let raw = raw(32), let key = try? P256.Signing.PrivateKey(rawRepresentation: raw),
                  key.publicKey.x963Representation == Data(point) else { return nil }
            return NIOSSHPrivateKey(p256Key: key)
        case "ecdsa-sha2-nistp384":
            guard let raw = raw(48), let key = try? P384.Signing.PrivateKey(rawRepresentation: raw),
                  key.publicKey.x963Representation == Data(point) else { return nil }
            return NIOSSHPrivateKey(p384Key: key)
        case "ecdsa-sha2-nistp521":
            guard let raw = raw(66), let key = try? P521.Signing.PrivateKey(rawRepresentation: raw),
                  key.publicKey.x963Representation == Data(point) else { return nil }
            return NIOSSHPrivateKey(p521Key: key)
        default:
            return nil
        }
    }

    private static func pemECDSAKey(_ text: String) throws -> NIOSSHPrivateKey? {
        if let key = try? P256.Signing.PrivateKey(pemRepresentation: text) { return NIOSSHPrivateKey(p256Key: key) }
        if let key = try? P384.Signing.PrivateKey(pemRepresentation: text) { return NIOSSHPrivateKey(p384Key: key) }
        if let key = try? P521.Signing.PrivateKey(pemRepresentation: text) { return NIOSSHPrivateKey(p521Key: key) }
        return nil
    }

    /// The `openssh-key-v1` wrapper: cipher, KDF, one public key and the
    /// (possibly encrypted) private section.
    private struct OpenSSHContainer {
        let cipher: String
        let publicKey: [UInt8]
        let privateSection: [UInt8]

        init?(_ text: String) {
            guard let blob = SSHPrivateKeyLoader.openSSHBlob(text) else { return nil }
            var reader = Reader(blob)
            let magic = Array("openssh-key-v1".utf8) + [0]
            guard reader.read(count: magic.count) == magic,
                  let cipher = reader.readString(),
                  reader.readString() != nil,          // KDF name
                  reader.readStringBytes() != nil,     // KDF options: binary salt and rounds
                  reader.readUInt32() == 1,            // number of keys
                  let publicKey = reader.readStringBytes(),
                  let privateSection = reader.readStringBytes() else {
                return nil
            }
            self.cipher = cipher
            self.publicKey = publicKey
            self.privateSection = privateSection
        }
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

/// Algorithms Citadel adds to SwiftNIO SSH: RSA host and user keys, AES-CTR,
/// and Diffie-Hellman group 14, for servers that offer nothing newer.
nonisolated enum BuiltinSSHAlgorithms {
    private static let registration: Void = {
        NIOSSHAlgorithms.register(publicKey: Insecure.RSA.PublicKey.self, signature: Insecure.RSA.Signature.self)
        NIOSSHAlgorithms.register(transportProtectionScheme: AES128CTR.self)
        NIOSSHAlgorithms.register(keyExchangeAlgorithm: DiffieHellmanGroup14Sha256.self)
        NIOSSHAlgorithms.register(keyExchangeAlgorithm: DiffieHellmanGroup14Sha1.self)
    }()

    static func registerOnce() {
        _ = registration
    }
}
