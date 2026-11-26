import Darwin
import Foundation

/// Serial support checks that run without hardware: a pseudo-terminal pair
/// stands in for a USB serial adapter.
@main
struct SerialRegressionTests {
    nonisolated(unsafe) static var checks = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func main() throws {
        try testProfileCoding()
        testSettings()
        try testPseudoTerminal()
        testMissingDevice()
        print("PASS: \(checks) serial regression checks")
    }

    static func testProfileCoding() throws {
        // A profile saved before serial support existed.
        let legacy = #"{"id":"6B6A6C00-2FE4-4A10-8000-A00000000001","name":"web","host":"example.com","username":"me","port":22}"#
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: Data(legacy.utf8))
        expect(decoded.kind == .ssh, "Old profiles decode as SSH")
        expect(decoded.serial == SerialSettings(), "Old profiles get default serial settings")

        var settings = SerialSettings()
        settings.devicePath = "/dev/cu.usbserial-110"
        settings.baudRate = 9600
        settings.dataBits = 7
        settings.parity = .even
        settings.stopBits = 2
        settings.flowControl = .hardware
        settings.lineEnding = .crlf
        settings.localEcho = true
        let serial = ServerProfile(name: "console", host: "", username: "", kind: .serial, serial: settings)
        let roundTrip = try JSONDecoder().decode(ServerProfile.self, from: JSONEncoder().encode(serial))
        expect(roundTrip.kind == .serial && roundTrip.serial == settings, "Serial profiles round-trip")

        let partial = try JSONDecoder().decode(SerialSettings.self, from: Data(#"{"devicePath":"/dev/cu.x"}"#.utf8))
        expect(partial.devicePath == "/dev/cu.x" && partial.baudRate == 115_200 && partial.dataBits == 8, "Missing serial fields use defaults")
    }

    static func testSettings() {
        var settings = SerialSettings()
        expect(settings.summary == "115200 8N1", "Default summary")
        settings.baudRate = 9600; settings.dataBits = 7; settings.parity = .odd; settings.stopBits = 2
        expect(settings.summary == "9600 7O2", "Custom summary")

        let typed: ArraySlice<UInt8> = Array("ls\r".utf8)[...]
        settings.lineEnding = .cr
        expect(settings.translatingReturn(typed) == Array("ls\r".utf8), "CR is sent unchanged")
        settings.lineEnding = .lf
        expect(settings.translatingReturn(typed) == Array("ls\n".utf8), "Return can send LF")
        settings.lineEnding = .crlf
        expect(settings.translatingReturn(typed) == Array("ls\r\n".utf8), "Return can send CR+LF")
        expect(settings.translatingReturn(Array("a\nb".utf8)[...]) == Array("a\nb".utf8), "Only CR is translated")

        expect(DirectTerminalSession.echo(for: Array("a\r".utf8)[...]) == Array("a\r\n".utf8), "Local echo starts a new line on Return")
        expect(DirectTerminalSession.echo(for: [0x7f][...]) == [0x08, 0x20, 0x08], "Local echo erases on Delete")
    }

    nonisolated final class Events: @unchecked Sendable {
        let lock = NSLock()
        var received: [UInt8] = []
        var closed = false
        var closeError: String?
        let closedSignal = DispatchSemaphore(value: 0)

        func append(_ bytes: [UInt8]) { lock.lock(); received += bytes; lock.unlock() }
        func snapshot() -> [UInt8] { lock.lock(); defer { lock.unlock() }; return received }
        func close(_ error: Error?) {
            lock.lock(); closed = true; closeError = error?.localizedDescription; lock.unlock()
            closedSignal.signal()
        }
    }

    static func waitUntil(_ timeout: TimeInterval = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    static func readAvailable(_ fd: Int32, count expected: Int) -> [UInt8] {
        var result: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 256)
        _ = waitUntil {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 50) > 0 {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 { result += buffer.prefix(count) }
            }
            return result.count >= expected
        }
        return result
    }

    static func testPseudoTerminal() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        precondition(openpty(&master, &slave, nil, nil, nil) == 0, "openpty")
        defer { close(slave) }
        let path = String(cString: ttyname(slave))

        var settings = SerialSettings()
        settings.baudRate = 9600
        settings.dataBits = 7
        settings.parity = .even
        settings.stopBits = 2
        let events = Events()
        let port = try SerialPort.open(path: path, settings: settings, onData: { events.append($0) }, onClose: { events.close($0) })

        var options = termios()
        expect(tcgetattr(slave, &options) == 0, "Device settings readable")
        expect(options.c_cflag & tcflag_t(CSIZE) == tcflag_t(CS7), "7 data bits applied")
        expect(options.c_cflag & tcflag_t(PARENB) != 0 && options.c_cflag & tcflag_t(PARODD) == 0, "Even parity applied")
        expect(options.c_cflag & tcflag_t(CSTOPB) != 0, "2 stop bits applied")
        expect(cfgetospeed(&options) == speed_t(9600), "9600 baud applied")
        expect(options.c_lflag & tcflag_t(ICANON | ECHO) == 0, "Raw mode: no line buffering or echo")

        do {
            _ = try SerialPort.open(path: path, settings: settings, onData: { _ in }, onClose: { _ in })
            preconditionFailure("A device that is already open must not open twice")
        } catch {
            expect(error.localizedDescription.contains("in use"), "Busy error: \(error.localizedDescription)")
        }

        let incoming = Array("boot: OK\r\n".utf8)
        _ = incoming.withUnsafeBytes { write(master, $0.baseAddress, incoming.count) }
        expect(waitUntil { events.snapshot() == incoming }, "Bytes from the device are delivered")

        port.write(Array("help\r".utf8))
        expect(readAvailable(master, count: 5) == Array("help\r".utf8), "Bytes are written to the device")

        // The other end going away is reported as a disconnect.
        close(master)
        expect(events.closedSignal.wait(timeout: .now() + 2) == .success, "Disconnect is reported")
        expect(events.closeError?.contains("disconnected") == true, "Disconnect has a message: \(events.closeError ?? "nil")")

        // A user close reports no error.
        var master2: Int32 = -1
        var slave2: Int32 = -1
        precondition(openpty(&master2, &slave2, nil, nil, nil) == 0, "openpty")
        defer { close(master2); close(slave2) }
        let events2 = Events()
        let port2 = try SerialPort.open(path: String(cString: ttyname(slave2)), settings: SerialSettings(), onData: { events2.append($0) }, onClose: { events2.close($0) })
        port2.close()
        expect(events2.closedSignal.wait(timeout: .now() + 2) == .success && events2.closeError == nil, "User close reports no error")
        port2.write(Array("ignored".utf8))
        expect(readAvailable(master2, count: 1).isEmpty, "Writes after close are dropped")
        let reopened = try SerialPort.open(path: String(cString: ttyname(slave2)), settings: SerialSettings(), onData: { _ in }, onClose: { _ in })
        reopened.close()
        checks += 1
    }

    static func testMissingDevice() {
        do {
            _ = try SerialPort.open(path: "/dev/cu.ornithopter-missing", settings: SerialSettings(), onData: { _ in }, onClose: { _ in })
            preconditionFailure("A missing device must not open")
        } catch {
            expect(error.localizedDescription.contains("not connected"), "Missing device message: \(error.localizedDescription)")
        }
    }
}
