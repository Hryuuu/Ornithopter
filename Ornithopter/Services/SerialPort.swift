//
//  SerialPort.swift
//  Ornithopter
//

import Darwin
import Foundation

/// A serial device opened with termios. All I/O runs on a private queue;
/// `onData` and `onClose` are called on that queue.
nonisolated final class SerialPort: DirectConnection, @unchecked Sendable {
    struct PortError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // ioctl request codes from <sys/ttycom.h> and <IOKit/serial/ioss.h>;
    // Swift does not import the _IO/_IOW macros.
    private static let TIOCEXCL: UInt = 0x2000_740D        // _IO('t', 13)
    private static let IOSSIOSPEED: UInt = 0x8008_5402     // _IOW('T', 2, speed_t)

    /// Devices this app has open. TIOCEXCL keeps other programs out, but some
    /// drivers (and pseudo-terminals) do not enforce it against this process.
    private static let openPathsLock = NSLock()
    nonisolated(unsafe) private static var openPaths: Set<String> = []

    private static func claim(_ path: String) -> Bool {
        openPathsLock.lock(); defer { openPathsLock.unlock() }
        return openPaths.insert(path).inserted
    }

    private static func release(_ path: String) {
        openPathsLock.lock(); openPaths.remove(path); openPathsLock.unlock()
    }

    let path: String
    private let queue = DispatchQueue(label: "kr.co.kucc.Ornithopter.serial")
    private let onData: @Sendable ([UInt8]) -> Void
    private let onClose: @Sendable (Error?) -> Void
    private var fd: Int32
    private var source: DispatchSourceRead?
    private var isClosed = false

    private init(path: String, fd: Int32, onData: @escaping @Sendable ([UInt8]) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        self.path = path
        self.fd = fd
        self.onData = onData
        self.onClose = onClose
    }

    deinit {
        if !isClosed { Self.release(path) }
        // Cancel before closing: closing a descriptor under a live dispatch
        // source is a libdispatch error.
        let descriptor = fd
        if let source {
            source.setCancelHandler { if descriptor >= 0 { Darwin.close(descriptor) } }
            source.cancel()
        } else if descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }

    /// Opens and configures the device. Throws a readable error for missing,
    /// busy or unconfigurable devices.
    static func open(
        path: String,
        settings: SerialSettings,
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (Error?) -> Void
    ) throws -> SerialPort {
        guard claim(path) else {
            throw openError(path: path, code: EBUSY)
        }

        // O_NONBLOCK: do not wait for carrier detect; reads stay non-blocking.
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            release(path)
            throw openError(path: path, code: code)
        }

        do {
            // Keep other programs from opening the same device and mixing data.
            if ioctl(fd, TIOCEXCL) == -1 {
                throw posixError("Unable to lock %@", path: path, code: errno)
            }
            try configure(fd, path: path, settings: settings)
        } catch {
            Darwin.close(fd)
            release(path)
            throw error
        }

        let port = SerialPort(path: path, fd: fd, onData: onData, onClose: onClose)
        port.startReading()
        return port
    }

    /// Sends bytes; a stalled device (flow control) gives up after a few seconds.
    func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        queue.async { [self] in
            guard !isClosed else { return }
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            var offset = 0
            while offset < bytes.count {
                let count = bytes.withUnsafeBytes { buffer in
                    Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
                }
                if count > 0 {
                    offset += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    guard ProcessInfo.processInfo.systemUptime < deadline else { return }
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 100)
                } else {
                    finish(Self.disconnectedError(path: path, code: errno))
                    return
                }
            }
        }
    }

    /// Serial lines have no window size.
    func resize(columns: Int, rows: Int) {}

    func sendBreak() {
        queue.async { [self] in
            guard !isClosed else { return }
            tcsendbreak(fd, 0)
        }
    }

    /// Closes the device. `onClose` is called once, with nil for a user close.
    func close() {
        queue.async { [self] in finish(nil) }
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        self.source = source
        source.resume()
    }

    private func drain() {
        guard !isClosed else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                onData(Array(buffer.prefix(count)))
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                // 0 or ENXIO/EIO: the device went away (e.g. USB unplugged).
                finish(Self.disconnectedError(path: path, code: count == 0 ? 0 : errno))
                return
            }
        }
    }

    /// Runs on `queue`.
    private func finish(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        Self.release(path)
        let descriptor = fd
        fd = -1
        if let source {
            source.setCancelHandler { Darwin.close(descriptor) }
            source.cancel()
            self.source = nil
        } else {
            Darwin.close(descriptor)
        }
        onClose(error)
    }

    private static func configure(_ fd: Int32, path: String, settings: SerialSettings) throws {
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else {
            throw posixError("Unable to read settings of %@", path: path, code: errno)
        }

        cfmakeraw(&options)
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)

        options.c_cflag &= ~tcflag_t(CSIZE)
        switch settings.dataBits {
        case 5: options.c_cflag |= tcflag_t(CS5)
        case 6: options.c_cflag |= tcflag_t(CS6)
        case 7: options.c_cflag |= tcflag_t(CS7)
        default: options.c_cflag |= tcflag_t(CS8)
        }

        options.c_cflag &= ~tcflag_t(PARENB | PARODD)
        switch settings.parity {
        case .none: break
        case .even: options.c_cflag |= tcflag_t(PARENB)
        case .odd: options.c_cflag |= tcflag_t(PARENB | PARODD)
        }

        if settings.stopBits == 2 {
            options.c_cflag |= tcflag_t(CSTOPB)
        } else {
            options.c_cflag &= ~tcflag_t(CSTOPB)
        }

        options.c_cflag &= ~tcflag_t(CCTS_OFLOW | CRTS_IFLOW)
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        switch settings.flowControl {
        case .none: break
        case .hardware: options.c_cflag |= tcflag_t(CCTS_OFLOW | CRTS_IFLOW)
        case .software: options.c_iflag |= tcflag_t(IXON | IXOFF)
        }

        // Return from read as soon as one byte is available.
        withUnsafeMutableBytes(of: &options.c_cc) { cc in
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
        }

        let speed = speed_t(settings.baudRate)
        cfsetspeed(&options, speed)
        if tcsetattr(fd, TCSANOW, &options) != 0 {
            // Non-standard rates: apply the rest with a standard rate, then
            // set the real rate with the macOS-specific ioctl.
            cfsetspeed(&options, speed_t(B9600))
            guard tcsetattr(fd, TCSANOW, &options) == 0 else {
                throw posixError("Unable to apply settings to %@", path: path, code: errno)
            }
            var requested = speed
            guard ioctl(fd, IOSSIOSPEED, &requested) == 0 else {
                throw PortError(message: String(format: NSLocalizedString("%@ does not support %d baud.", comment: "Serial baud rate error"), path, settings.baudRate))
            }
        }

        tcflush(fd, TCIOFLUSH)
    }

    private static func openError(path: String, code: Int32) -> PortError {
        switch code {
        case ENOENT, ENXIO:
            return PortError(message: String(format: NSLocalizedString("%@ is not connected.", comment: "Serial device missing"), path))
        case EBUSY:
            return PortError(message: String(format: NSLocalizedString("%@ is in use by another program.", comment: "Serial device busy"), path))
        case EACCES, EPERM:
            return PortError(message: String(format: NSLocalizedString("Permission denied for %@.", comment: "Serial device permission"), path))
        default:
            return posixError("Unable to open %@", path: path, code: code)
        }
    }

    private static func disconnectedError(path: String, code: Int32) -> PortError {
        PortError(message: String(format: NSLocalizedString("%@ was disconnected.", comment: "Serial device disconnected"), path))
    }

    private static func posixError(_ format: String, path: String, code: Int32) -> PortError {
        let reason = String(cString: strerror(code))
        return PortError(message: String(format: NSLocalizedString(format, comment: "Serial device error"), path) + " (\(reason))")
    }
}

/// Serial devices currently present. Uses /dev/cu.* (call-out devices):
/// /dev/tty.* can block waiting for carrier detect.
nonisolated enum SerialDeviceList {
    static func devicePaths() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names
            .filter { $0.hasPrefix("cu.") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { "/dev/" + $0 }
    }
}
