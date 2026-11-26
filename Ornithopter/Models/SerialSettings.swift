//
//  SerialSettings.swift
//  Ornithopter
//

import Foundation

nonisolated enum ConnectionKind: String, Codable, Sendable {
    case ssh
    case serial
    case telnet
}

/// Line settings for a serial device profile. Defaults match the most common
/// console setup: 115200 baud, 8 data bits, no parity, 1 stop bit (8N1).
nonisolated struct SerialSettings: Codable, Equatable, Sendable {
    enum Parity: String, Codable, CaseIterable, Sendable {
        case none, even, odd
    }

    enum FlowControl: String, Codable, CaseIterable, Sendable {
        case none
        /// RTS/CTS
        case hardware
        /// XON/XOFF
        case software
    }

    /// What the Return key sends to the device.
    enum LineEnding: String, Codable, CaseIterable, Sendable {
        case cr, lf, crlf

        var bytes: [UInt8] {
            switch self {
            case .cr: return [0x0d]
            case .lf: return [0x0a]
            case .crlf: return [0x0d, 0x0a]
            }
        }
    }

    static let commonBaudRates = [300, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600]

    var devicePath = ""
    var baudRate = 115_200
    var dataBits = 8
    var parity = Parity.none
    var stopBits = 1
    var flowControl = FlowControl.none
    var lineEnding = LineEnding.cr
    var localEcho = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SerialSettings()
        devicePath = try container.decodeIfPresent(String.self, forKey: .devicePath) ?? defaults.devicePath
        baudRate = try container.decodeIfPresent(Int.self, forKey: .baudRate) ?? defaults.baudRate
        dataBits = try container.decodeIfPresent(Int.self, forKey: .dataBits) ?? defaults.dataBits
        parity = try container.decodeIfPresent(Parity.self, forKey: .parity) ?? defaults.parity
        stopBits = try container.decodeIfPresent(Int.self, forKey: .stopBits) ?? defaults.stopBits
        flowControl = try container.decodeIfPresent(FlowControl.self, forKey: .flowControl) ?? defaults.flowControl
        lineEnding = try container.decodeIfPresent(LineEnding.self, forKey: .lineEnding) ?? defaults.lineEnding
        localEcho = try container.decodeIfPresent(Bool.self, forKey: .localEcho) ?? defaults.localEcho
    }

    /// Short form for lists and the terminal header, e.g. "115200 8N1".
    var summary: String {
        let parityLetter: String
        switch parity {
        case .none: parityLetter = "N"
        case .even: parityLetter = "E"
        case .odd: parityLetter = "O"
        }
        return "\(baudRate) \(dataBits)\(parityLetter)\(stopBits)"
    }

    var deviceName: String {
        (devicePath as NSString).lastPathComponent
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
