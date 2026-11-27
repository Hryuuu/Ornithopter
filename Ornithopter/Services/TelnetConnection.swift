//
//  TelnetConnection.swift
//  Ornithopter
//

import Foundation
import Network

/// Minimal Telnet client protocol (RFC 854) with the options a terminal
/// needs: ECHO and SUPPRESS-GO-AHEAD from the server, TERMINAL-TYPE
/// (RFC 1091) and NAWS window size (RFC 1073) from us. Every other option
/// is refused. Pure state machine: bytes in, data and replies out.
nonisolated struct TelnetNegotiator {
    enum Command {
        static let se: UInt8 = 240
        static let nop: UInt8 = 241
        static let brk: UInt8 = 243
        static let sb: UInt8 = 250
        static let will: UInt8 = 251
        static let wont: UInt8 = 252
        static let `do`: UInt8 = 253
        static let dont: UInt8 = 254
        static let iac: UInt8 = 255
    }

    enum Option {
        static let echo: UInt8 = 1
        static let suppressGoAhead: UInt8 = 3
        static let terminalType: UInt8 = 24
        static let windowSize: UInt8 = 31
    }

    /// RFC 1143-style state, enough to never answer our own requests.
    private enum OptionState { case off, requested, on }

    private enum ParseState {
        case data
        case iac
        case negotiation(UInt8)
        case subnegotiation
        case subnegotiationIAC
    }

    /// Options the server may enable on its side.
    private static let acceptedRemote: Set<UInt8> = [Option.echo, Option.suppressGoAhead]
    /// Options we enable on our side when asked.
    private static let acceptedLocal: Set<UInt8> = [Option.suppressGoAhead, Option.terminalType, Option.windowSize]

    var terminalType: String
    private(set) var columns: Int
    private(set) var rows: Int
    private var parseState = ParseState.data
    private var subnegotiation: [UInt8] = []
    private var local: [UInt8: OptionState] = [:]
    private var remote: [UInt8: OptionState] = [:]
    private var previousWasCR = false

    init(terminalType: String, columns: Int, rows: Int) {
        self.terminalType = terminalType
        self.columns = columns
        self.rows = rows
    }

    /// True once the server has agreed to echo what we type.
    var serverEchoes: Bool { remote[Option.echo] == .on }

    /// Sent right after connecting: ask for character-at-a-time input and
    /// offer our terminal type and window size.
    mutating func initialRequests() -> [UInt8] {
        remote[Option.suppressGoAhead] = .requested
        local[Option.terminalType] = .requested
        local[Option.windowSize] = .requested
        return [Command.iac, Command.do, Option.suppressGoAhead,
                Command.iac, Command.will, Option.terminalType,
                Command.iac, Command.will, Option.windowSize]
    }

    /// Splits received bytes into terminal data and protocol replies.
    mutating func receive<Bytes: Sequence>(_ bytes: Bytes) -> (data: [UInt8], replies: [UInt8]) where Bytes.Element == UInt8 {
        var data: [UInt8] = []
        var replies: [UInt8] = []

        for byte in bytes {
            switch parseState {
            case .data:
                if byte == Command.iac {
                    parseState = .iac
                } else if byte == 0, previousWasCR {
                    // NVT "CR NUL" is a bare carriage return.
                    previousWasCR = false
                } else {
                    data.append(byte)
                    previousWasCR = byte == 0x0d
                }
            case .iac:
                switch byte {
                case Command.iac:
                    data.append(Command.iac)
                    previousWasCR = false
                    parseState = .data
                case Command.will, Command.wont, Command.do, Command.dont:
                    parseState = .negotiation(byte)
                case Command.sb:
                    subnegotiation.removeAll()
                    parseState = .subnegotiation
                default:
                    // NOP, GA, DM, AYT and similar carry nothing to show.
                    parseState = .data
                }
            case .negotiation(let command):
                replies += negotiate(command, option: byte)
                parseState = .data
            case .subnegotiation:
                if byte == Command.iac {
                    parseState = .subnegotiationIAC
                } else if subnegotiation.count < 1024 {
                    subnegotiation.append(byte)
                }
            case .subnegotiationIAC:
                if byte == Command.se {
                    replies += handleSubnegotiation(subnegotiation)
                    parseState = .data
                } else {
                    // IAC IAC inside a subnegotiation is a literal 255.
                    if byte == Command.iac { subnegotiation.append(byte) }
                    parseState = .subnegotiation
                }
            }
        }

        return (data, replies)
    }

    /// Updates the window size; returns the NAWS report when it is enabled.
    mutating func resize(columns: Int, rows: Int) -> [UInt8] {
        self.columns = columns
        self.rows = rows
        return local[Option.windowSize] == .on ? windowSizeReport() : []
    }

    /// Doubles IAC bytes in outgoing data.
    static func escape(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.contains(Command.iac) else { return bytes }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + 4)
        for byte in bytes {
            output.append(byte)
            if byte == Command.iac { output.append(Command.iac) }
        }
        return output
    }

    private mutating func negotiate(_ command: UInt8, option: UInt8) -> [UInt8] {
        switch command {
        case Command.will:
            let state = remote[option] ?? .off
            guard Self.acceptedRemote.contains(option) else {
                return [Command.iac, Command.dont, option]
            }
            remote[option] = .on
            return state == .off ? [Command.iac, Command.do, option] : []
        case Command.wont:
            let state = remote[option] ?? .off
            remote[option] = .off
            return state == .on ? [Command.iac, Command.dont, option] : []
        case Command.do:
            let state = local[option] ?? .off
            guard Self.acceptedLocal.contains(option) else {
                return [Command.iac, Command.wont, option]
            }
            local[option] = .on
            var reply: [UInt8] = state == .off ? [Command.iac, Command.will, option] : []
            if option == Option.windowSize, state != .on {
                reply += windowSizeReport()
            }
            return reply
        case Command.dont:
            let state = local[option] ?? .off
            local[option] = .off
            return state == .on ? [Command.iac, Command.wont, option] : []
        default:
            return []
        }
    }

    private func handleSubnegotiation(_ bytes: [UInt8]) -> [UInt8] {
        // TERMINAL-TYPE SEND (1) -> TERMINAL-TYPE IS (0) <name>
        guard bytes.count >= 2, bytes[0] == Option.terminalType, bytes[1] == 1,
              local[Option.terminalType] == .on else {
            return []
        }
        return [Command.iac, Command.sb, Option.terminalType, 0]
            + Self.escape(Array(terminalType.utf8))
            + [Command.iac, Command.se]
    }

    private func windowSizeReport() -> [UInt8] {
        let width = UInt16(clamping: columns)
        let height = UInt16(clamping: rows)
        let size = [UInt8(width >> 8), UInt8(width & 0xff), UInt8(height >> 8), UInt8(height & 0xff)]
        return [Command.iac, Command.sb, Option.windowSize] + Self.escape(size) + [Command.iac, Command.se]
    }
}

/// A Telnet or raw TCP connection. Callbacks run on a private queue.
nonisolated final class TelnetConnection: DirectConnection, @unchecked Sendable {
    struct ConnectionError: LocalizedError {
        let message: String
        /// macOS Local Network privacy blocked the connection.
        var localNetworkDenied = false
        var errorDescription: String? { message }
    }

    struct Callbacks: Sendable {
        let onReady: @Sendable () -> Void
        let onData: @Sendable ([UInt8]) -> Void
        let onClose: @Sendable (Error?) -> Void
        let onServerEchoChange: @Sendable (Bool) -> Void
    }

    private let queue = DispatchQueue(label: "kr.co.kucc.Ornithopter.telnet")
    private let connection: NWConnection
    private let settings: TelnetSettings
    private let callbacks: Callbacks
    private var negotiator: TelnetNegotiator
    private var isReady = false
    private var isClosed = false
    private var serverEchoes = false
    private var checkedLocalNetwork = false
    private var isCheckingLocalNetwork = false

    private init(connection: NWConnection, settings: TelnetSettings, columns: Int, rows: Int, callbacks: Callbacks) {
        self.connection = connection
        self.settings = settings
        self.callbacks = callbacks
        negotiator = TelnetNegotiator(terminalType: settings.terminalType, columns: columns, rows: rows)
    }

    /// Starts connecting. `onReady` or `onClose` follows.
    static func open(settings: TelnetSettings, columns: Int, rows: Int, callbacks: Callbacks) -> TelnetConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.noDelay = true
        let port = NWEndpoint.Port(rawValue: UInt16(clamping: settings.port)) ?? 23
        let connection = NWConnection(host: NWEndpoint.Host(settings.trimmedHost), port: port, using: NWParameters(tls: nil, tcp: tcp))
        let telnet = TelnetConnection(connection: connection, settings: settings, columns: columns, rows: rows, callbacks: callbacks)
        telnet.start()
        return telnet
    }

    func write(_ bytes: [UInt8]) {
        queue.async { [self] in
            guard isReady, !isClosed, !bytes.isEmpty else { return }
            send(settings.mode == .telnet ? TelnetNegotiator.escape(bytes) : bytes)
        }
    }

    /// Telnet BREAK. Raw TCP has no break signal.
    func sendBreak() {
        queue.async { [self] in
            guard isReady, !isClosed, settings.mode == .telnet else { return }
            send([TelnetNegotiator.Command.iac, TelnetNegotiator.Command.brk])
        }
    }

    func resize(columns: Int, rows: Int) {
        queue.async { [self] in
            let report = negotiator.resize(columns: columns, rows: rows)
            guard isReady, !isClosed, settings.mode == .telnet, !report.isEmpty else { return }
            send(report)
        }
    }

    func close() {
        queue.async { [self] in finish(nil) }
    }

    private func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !isReady, !isClosed else { return }
                isReady = true
                callbacks.onReady()
                if settings.mode == .telnet {
                    send(negotiator.initialRequests())
                }
                receive()
            case .waiting(let error):
                if isCheckingLocalNetwork {
                    break
                } else if checkedLocalNetwork {
                    // Unreachable for now; report it instead of retrying
                    // silently. The user can reconnect.
                    finish(Self.connectError(error, address: settings.address))
                } else {
                    checkLocalNetwork(after: error)
                }
            case .failed(let error):
                finish(Self.connectError(error, address: settings.address))
            case .cancelled:
                finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Local Network privacy blocks connections to the local network until
    /// the user allows them. Waits for that, then tries once more.
    private func checkLocalNetwork(after error: NWError) {
        checkedLocalNetwork = true
        isCheckingLocalNetwork = true
        let host = settings.trimmedHost
        let port = settings.port
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = LocalNetworkAccess.waitForAccess(
                host: host,
                port: port,
                timeout: 10,
                isCancelled: { [weak self] in
                    guard let self else { return true }
                    return queue.sync { self.isClosed || self.isReady }
                },
                onWaiting: {}
            )
            guard let self else { return }
            queue.async { self.finishLocalNetworkCheck(outcome, error: error) }
        }
    }

    /// Runs on `queue`.
    private func finishLocalNetworkCheck(_ outcome: LocalNetworkAccess.Outcome, error: NWError) {
        isCheckingLocalNetwork = false
        guard !isClosed, !isReady else { return }
        switch outcome {
        case .reachable:
            connection.restart()
        case .denied:
            let reason = NSLocalizedString("Local Network access is off", comment: "Telnet connect error")
            finish(ConnectionError(message: "\(settings.address): \(reason)", localNetworkDenied: true))
        case .unreachable:
            finish(Self.connectError(error, address: settings.address))
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self, !isClosed else { return }
            if let content, !content.isEmpty {
                handleIncoming(content)
            }
            if let error {
                finish(ConnectionError(message: error.localizedDescription))
            } else if isComplete {
                finish(ConnectionError(message: String(format: NSLocalizedString("Connection closed by %@.", comment: "Telnet server closed the connection"), settings.address)))
            } else {
                receive()
            }
        }
    }

    private func handleIncoming(_ content: Data) {
        guard settings.mode == .telnet else {
            callbacks.onData(Array(content))
            return
        }

        let result = negotiator.receive(content)
        if !result.replies.isEmpty { send(result.replies) }
        if !result.data.isEmpty { callbacks.onData(result.data) }
        if negotiator.serverEchoes != serverEchoes {
            serverEchoes = negotiator.serverEchoes
            callbacks.onServerEchoChange(serverEchoes)
        }
    }

    private func send(_ bytes: [UInt8]) {
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            guard let self, let error else { return }
            queue.async { self.finish(ConnectionError(message: error.localizedDescription)) }
        })
    }

    /// Runs on `queue`.
    private func finish(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        callbacks.onClose(error)
    }

    private static func connectError(_ error: NWError, address: String) -> ConnectionError {
        let reason: String
        switch error {
        case .posix(let code) where code == .ECONNREFUSED:
            reason = NSLocalizedString("Connection refused", comment: "Telnet connect error")
        case .posix(let code) where code == .ETIMEDOUT:
            reason = NSLocalizedString("Connection timed out", comment: "Telnet connect error")
        case .dns:
            reason = NSLocalizedString("Host not found", comment: "Telnet connect error")
        default:
            reason = error.localizedDescription
        }
        return ConnectionError(message: "\(address): \(reason)")
    }
}
