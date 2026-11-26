//
//  TelnetSettings.swift
//  Ornithopter
//

import Foundation

/// Connection settings for a Telnet (or raw TCP) profile. The host lives
/// here, not in ServerProfile.host, so Telnet profiles never appear as SSH
/// targets (for example in Copy to Server).
nonisolated struct TelnetSettings: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable {
        /// Telnet option negotiation (RFC 854).
        case telnet
        /// Bytes as they are, for device servers such as ser2net raw ports.
        case raw
    }

    /// What the Return key sends.
    enum LineEnding: String, Codable, CaseIterable, Sendable {
        case crlf, crnul, cr, lf

        var bytes: [UInt8] {
            switch self {
            case .crlf: return [0x0d, 0x0a]
            case .crnul: return [0x0d, 0x00]
            case .cr: return [0x0d]
            case .lf: return [0x0a]
            }
        }
    }

    var host = ""
    var port = 23
    var mode = Mode.telnet
    var lineEnding = LineEnding.crlf
    /// Raw mode only. In Telnet mode the server negotiates who echoes.
    var localEcho = false
    var terminalType = "XTERM-256COLOR"

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = TelnetSettings()
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? defaults.mode
        lineEnding = try container.decodeIfPresent(LineEnding.self, forKey: .lineEnding) ?? defaults.lineEnding
        localEcho = try container.decodeIfPresent(Bool.self, forKey: .localEcho) ?? defaults.localEcho
        terminalType = try container.decodeIfPresent(String.self, forKey: .terminalType) ?? defaults.terminalType
    }

    var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "router.local:23"
    var address: String {
        let host = trimmedHost
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Converts the terminal's Return (CR) to the configured line ending.
    func translatingReturn(_ data: ArraySlice<UInt8>) -> [UInt8] {
        guard lineEnding != .cr, data.contains(0x0d) else {
            return Array(data)
        }

        var output: [UInt8] = []
        output.reserveCapacity(data.count + 4)
        for byte in data {
            if byte == 0x0d {
                output.append(contentsOf: lineEnding.bytes)
            } else {
                output.append(byte)
            }
        }
        return output
    }
}
