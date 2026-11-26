import Darwin
import Foundation

/// Telnet checks: the negotiation state machine, plus real connections to a
/// small TCP server running inside the test on 127.0.0.1.
@main
struct TelnetRegressionTests {
    nonisolated(unsafe) static var checks = 0

    static let IAC: UInt8 = 255, WILL: UInt8 = 251, WONT: UInt8 = 252, DO: UInt8 = 253, DONT: UInt8 = 254
    static let SB: UInt8 = 250, SE: UInt8 = 240, BRK: UInt8 = 243
    static let ECHO: UInt8 = 1, SGA: UInt8 = 3, TTYPE: UInt8 = 24, NAWS: UInt8 = 31, BINARY: UInt8 = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func main() throws {
        try testSettings()
        testNegotiator()
        try testLiveTelnet()
        try testLiveRaw()
        testRefused()
        print("PASS: \(checks) telnet regression checks")
    }

    static func testSettings() throws {
        let legacy = #"{"id":"6B6A6C00-2FE4-4A10-8000-A00000000002","name":"web","host":"example.com","username":"me","port":22}"#
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: Data(legacy.utf8))
        expect(decoded.kind == .ssh && decoded.telnet == TelnetSettings(), "Old profiles decode as SSH with default Telnet settings")

        var settings = TelnetSettings()
        settings.host = " router.local "
        settings.port = 2323
        settings.mode = .raw
        settings.lineEnding = .crnul
        settings.localEcho = true
        let profile = ServerProfile(name: "r", host: "", username: "", kind: .telnet, telnet: settings)
        let roundTrip = try JSONDecoder().decode(ServerProfile.self, from: JSONEncoder().encode(profile))
        expect(roundTrip.kind == .telnet && roundTrip.telnet == settings, "Telnet profiles round-trip")
        expect(roundTrip.host.isEmpty, "Telnet hosts never fill the SSH host field")
        expect(settings.address == "router.local:2323", "Address trims the host")
        settings.host = "fe80::1"
        expect(settings.address == "[fe80::1]:2323", "IPv6 address is bracketed")

        let typed = Array("ls\r".utf8)[...]
        settings.lineEnding = .crlf
        expect(settings.translatingReturn(typed) == Array("ls\r\n".utf8), "Return sends CR LF")
        settings.lineEnding = .crnul
        expect(settings.translatingReturn(typed) == [0x6c, 0x73, 0x0d, 0x00], "Return sends CR NUL")
        settings.lineEnding = .cr
        expect(settings.translatingReturn(typed) == Array("ls\r".utf8), "Return sends CR")
        settings.lineEnding = .lf
        expect(settings.translatingReturn(typed) == Array("ls\n".utf8), "Return sends LF")
    }

    static func testNegotiator() {
        var n = TelnetNegotiator(terminalType: "XTERM-256COLOR", columns: 80, rows: 24)
        expect(n.initialRequests() == [IAC, DO, SGA, IAC, WILL, TTYPE, IAC, WILL, NAWS], "Initial requests")

        var r = n.receive(Array("hello".utf8))
        expect(r.data == Array("hello".utf8) && r.replies.isEmpty, "Plain data passes through")

        r = n.receive([0x41, IAC, IAC, 0x42])
        expect(r.data == [0x41, 255, 0x42], "IAC IAC is a literal 255")

        r = n.receive([0x0d, 0x00, 0x0d, 0x0a, 0x00])
        expect(r.data == [0x0d, 0x0d, 0x0a, 0x00], "CR NUL becomes CR; other NULs stay")

        expect(!n.serverEchoes, "No server echo before negotiation")
        r = n.receive([IAC, WILL, ECHO])
        expect(r.replies == [IAC, DO, ECHO] && n.serverEchoes, "Server echo is accepted")
        r = n.receive([IAC, WILL, ECHO])
        expect(r.replies.isEmpty, "Repeated WILL is not answered again (no loops)")

        r = n.receive([IAC, WILL, SGA])
        expect(r.replies.isEmpty, "Our own SGA request is not answered twice")

        r = n.receive([IAC, WILL, BINARY])
        expect(r.replies == [IAC, DONT, BINARY], "Unsupported server options are refused")
        r = n.receive([IAC, DO, 99])
        expect(r.replies == [IAC, WONT, 99], "Unsupported local options are refused")

        r = n.receive([IAC, DO, TTYPE])
        expect(r.replies.isEmpty, "Requested terminal type is confirmed silently")
        r = n.receive([IAC, SB, TTYPE, 1, IAC, SE])
        expect(r.replies == [IAC, SB, TTYPE, 0] + Array("XTERM-256COLOR".utf8) + [IAC, SE], "Terminal type is reported")

        expect(n.resize(columns: 100, rows: 30).isEmpty, "No size report before NAWS is agreed")
        r = n.receive([IAC, DO, NAWS])
        expect(r.replies == [IAC, SB, NAWS, 0, 100, 0, 30, IAC, SE], "Window size is reported when NAWS is agreed")
        expect(n.resize(columns: 255, rows: 40) == [IAC, SB, NAWS, 0, 255, 255, 0, 40, IAC, SE], "Resize reports again and escapes 255")

        r = n.receive([IAC, DONT, NAWS])
        expect(r.replies == [IAC, WONT, NAWS], "NAWS can be turned off")
        expect(n.resize(columns: 90, rows: 20).isEmpty, "No reports after NAWS is off")

        r = n.receive([IAC, WONT, ECHO])
        expect(r.replies == [IAC, DONT, ECHO] && !n.serverEchoes, "Server can stop echoing")

        // Commands split across reads.
        var split = TelnetNegotiator(terminalType: "VT100", columns: 80, rows: 24)
        expect(split.receive([0x61, IAC]).data == [0x61], "Data before a split command")
        r = split.receive([WILL])
        expect(r.data.isEmpty && r.replies.isEmpty, "Half a command waits")
        r = split.receive([ECHO, 0x62])
        expect(r.replies == [IAC, DO, ECHO] && r.data == [0x62], "Split command completes")
        r = split.receive([IAC, 241, 0x63])
        expect(r.data == [0x63] && r.replies.isEmpty, "NOP is dropped")

        expect(TelnetNegotiator.escape([1, 255, 2]) == [1, 255, 255, 2], "Outgoing 255 is doubled")
    }

    // MARK: - Live connections

    nonisolated final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: [UInt8] = []
        private(set) var closeMessage: String?
        private(set) var echo: Bool?
        let ready = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)

        func append(_ data: [UInt8]) { lock.lock(); bytes += data; lock.unlock() }
        func snapshot() -> [UInt8] { lock.lock(); defer { lock.unlock() }; return bytes }
        func close(_ error: Error?) { lock.lock(); closeMessage = error?.localizedDescription ?? ""; lock.unlock(); closed.signal() }
        func setEcho(_ value: Bool) { lock.lock(); echo = value; lock.unlock() }
        func echoValue() -> Bool? { lock.lock(); defer { lock.unlock() }; return echo }

        var callbacks: TelnetConnection.Callbacks {
            .init(onReady: { self.ready.signal() },
                  onData: { self.append($0) },
                  onClose: { self.close($0) },
                  onServerEchoChange: { self.setEcho($0) })
        }
    }

    /// A one-connection TCP server on 127.0.0.1.
    nonisolated final class TestServer: @unchecked Sendable {
        let listener: Int32
        let port: Int
        private(set) var client: Int32 = -1
        private let accepted = DispatchSemaphore(value: 0)

        init() {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    precondition(bind(fd, $0, length) == 0, "bind")
                    precondition(getsockname(fd, $0, &length) == 0, "getsockname")
                }
            }
            precondition(listen(fd, 1) == 0, "listen")
            listener = fd
            port = Int(UInt16(bigEndian: address.sin_port))
            DispatchQueue.global().async { [self] in
                client = accept(listener, nil, nil)
                accepted.signal()
            }
        }

        func waitForClient() -> Bool { accepted.wait(timeout: .now() + 5) == .success && client >= 0 }

        func send(_ bytes: [UInt8]) {
            _ = bytes.withUnsafeBytes { Darwin.write(client, $0.baseAddress, bytes.count) }
        }

        /// Reads until `expected` bytes arrive or two seconds pass.
        func read(count expected: Int) -> [UInt8] {
            var result: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 512)
            let deadline = Date().addingTimeInterval(2)
            while result.count < expected, Date() < deadline {
                var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
                if poll(&descriptor, 1, 50) > 0 {
                    let count = Darwin.read(client, &buffer, buffer.count)
                    if count <= 0 { break }
                    result += buffer.prefix(count)
                }
            }
            return result
        }

        func close() {
            if client >= 0 { Darwin.close(client) }
            Darwin.close(listener)
        }
    }

    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    static func testLiveTelnet() throws {
        let server = TestServer()
        var settings = TelnetSettings()
        settings.host = "127.0.0.1"
        settings.port = server.port
        let recorder = Recorder()
        let connection = TelnetConnection.open(settings: settings, columns: 80, rows: 24, callbacks: recorder.callbacks)

        expect(server.waitForClient(), "Server accepts the connection")
        expect(recorder.ready.wait(timeout: .now() + 5) == .success, "Connection becomes ready")
        expect(server.read(count: 9) == [IAC, DO, SGA, IAC, WILL, TTYPE, IAC, WILL, NAWS], "Client sends its initial requests")

        server.send([IAC, WILL, ECHO, IAC, WILL, SGA, IAC, DO, TTYPE, IAC, DO, NAWS, IAC, SB, TTYPE, 1, IAC, SE]
                    + Array("login: ".utf8) + [IAC, IAC] + Array("x".utf8))
        let expectedReplies = [IAC, DO, ECHO]
            + [IAC, SB, NAWS, 0, 80, 0, 24, IAC, SE]
            + [IAC, SB, TTYPE, 0] + Array("XTERM-256COLOR".utf8) + [IAC, SE]
        expect(server.read(count: expectedReplies.count) == expectedReplies, "Client answers negotiation")
        expect(waitUntil { recorder.snapshot() == Array("login: ".utf8) + [255] + Array("x".utf8) }, "Only data reaches the terminal")
        expect(waitUntil { recorder.echoValue() == true }, "Server echo is reported to the session")

        connection.write([0x41, 255, 0x0d, 0x0a])
        expect(server.read(count: 5) == [0x41, 255, 255, 0x0d, 0x0a], "Typed 255 is escaped")

        connection.resize(columns: 120, rows: 40)
        expect(server.read(count: 9) == [IAC, SB, NAWS, 0, 120, 0, 40, IAC, SE], "Window resize is sent")

        connection.sendBreak()
        expect(server.read(count: 2) == [IAC, BRK], "Break is sent as IAC BRK")

        server.close()
        expect(recorder.closed.wait(timeout: .now() + 5) == .success, "Server close is reported")
        expect(recorder.closeMessage?.contains("closed by 127.0.0.1") == true, "Close message names the server: \(recorder.closeMessage ?? "nil")")
    }

    static func testLiveRaw() throws {
        let server = TestServer()
        var settings = TelnetSettings()
        settings.host = "127.0.0.1"
        settings.port = server.port
        settings.mode = .raw
        let recorder = Recorder()
        let connection = TelnetConnection.open(settings: settings, columns: 80, rows: 24, callbacks: recorder.callbacks)
        defer { server.close() }

        expect(server.waitForClient() && recorder.ready.wait(timeout: .now() + 5) == .success, "Raw connection is ready")
        expect(server.read(count: 1).isEmpty, "Raw mode sends no negotiation")

        server.send([IAC, WILL, ECHO, 0x7a])
        expect(waitUntil { recorder.snapshot() == [IAC, WILL, ECHO, 0x7a] }, "Raw mode delivers bytes unchanged")
        connection.write([255, 0x41])
        expect(server.read(count: 2) == [255, 0x41], "Raw mode sends bytes unchanged")
        connection.sendBreak()
        expect(server.read(count: 1).isEmpty, "Raw mode has no break command")

        connection.close()
        expect(recorder.closed.wait(timeout: .now() + 5) == .success && recorder.closeMessage == "", "User close reports no error")
    }

    static func testRefused() {
        // Bind and close a socket to get a port with nothing listening.
        let server = TestServer()
        let port = server.port
        server.close()

        var settings = TelnetSettings()
        settings.host = "127.0.0.1"
        settings.port = port
        let recorder = Recorder()
        let connection = TelnetConnection.open(settings: settings, columns: 80, rows: 24, callbacks: recorder.callbacks)
        expect(recorder.closed.wait(timeout: .now() + 15) == .success, "Refused connection is reported")
        withExtendedLifetime(connection) {}
        expect(recorder.closeMessage?.contains("127.0.0.1:\(port)") == true, "Refusal names the address: \(recorder.closeMessage ?? "nil")")
    }
}
