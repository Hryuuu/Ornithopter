//
//  BuiltinSSHX11.swift
//  Ornithopter
//

import CLibssh2
import Darwin
import Foundation

/// X11 forwarding set up the way ssh does it: the server gets a random fake
/// cookie, and each forwarded connection's fake cookie is replaced with the
/// local display's real one before it reaches the X server (XQuartz).
nonisolated struct X11Forwarding: Sendable {
    enum Target: Equatable, Sendable {
        case unixSocket(String)
        case tcp(host: String, port: Int)
    }

    let target: Target
    let screen: Int32
    let fakeCookie: [UInt8]
    let realCookie: [UInt8]

    var fakeCookieHex: String { Self.hex(fakeCookie) }

    struct SetupError: Error {
        let message: String
    }

    static let xauthPaths = ["/opt/X11/bin/xauth", "/usr/X11/bin/xauth", "/usr/bin/xauth"]

    /// Reads DISPLAY and the display's cookie. Untrusted forwarding (-X)
    /// generates a cookie limited by the X SECURITY extension; when the X
    /// server cannot make one, the display's own cookie is used and `warning` says so.
    static func prepare(trusted: Bool) -> (forwarding: X11Forwarding?, warning: String?) {
        guard let display = currentDisplay() else {
            return (nil, "X11 forwarding requested but DISPLAY not set. Is XQuartz installed and running?")
        }
        guard let parsed = parse(display: display) else {
            return (nil, "X11 forwarding requested but DISPLAY \(display) is not supported.")
        }

        var warning: String?
        var cookie: [UInt8]?
        if let xauth = xauthPaths.first(where: FileManager.default.isExecutableFile(atPath:)) {
            if !trusted {
                cookie = untrustedCookie(xauth: xauth, display: parsed.xauthDisplay)
                if cookie == nil {
                    warning = "Warning: untrusted X11 forwarding setup failed; using the display's own cookie."
                }
            }
            if cookie == nil {
                cookie = run(xauth, ["list", parsed.xauthDisplay]).flatMap { parseCookie(fromXauthList: $0) }
            }
        }

        let fake = randomBytes(16)
        if cookie == nil {
            warning = "Warning: No xauth data; using fake authentication data for X11 forwarding."
        }
        return (X11Forwarding(target: parsed.target, screen: parsed.screen, fakeCookie: fake, realCookie: cookie ?? fake), warning)
    }

    static func currentDisplay() -> String? {
        if let display = ProcessInfo.processInfo.environment["DISPLAY"], !display.isEmpty { return display }
        // Apps started from Finder may not inherit DISPLAY; XQuartz sets it in launchd.
        let value = run("/bin/launchctl", ["getenv", "DISPLAY"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    /// `/path/to/socket:N[.S]` (XQuartz's launchd socket), `[unix]:N[.S]`, or `host:N[.S]`.
    static func parse(display: String) -> (target: Target, screen: Int32, xauthDisplay: String)? {
        guard let colon = display.lastIndex(of: ":") else { return nil }
        let host = String(display[..<colon])
        let numberPart = display[display.index(after: colon)...]
        let pieces = numberPart.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let number = Int(pieces[0]), number >= 0 else { return nil }
        let screen = pieces.count > 1 ? Int32(pieces[1]) ?? 0 : 0

        if host.hasPrefix("/") {
            let path = pieces.count > 1 ? "\(host):\(number)" : display
            return (.unixSocket(path), screen, "unix:\(number)")
        }
        if host.isEmpty || host == "unix" {
            return (.unixSocket("/tmp/.X11-unix/X\(number)"), screen, "unix:\(number)")
        }
        return (.tcp(host: host, port: 6000 + number), screen, "\(host):\(number)")
    }

    static func parseCookie(fromXauthList output: String) -> [UInt8]? {
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.count >= 3, fields[1] == "MIT-MAGIC-COOKIE-1", let cookie = bytes(fromHex: String(fields[2])) {
                return cookie
            }
        }
        return nil
    }

    private static func untrustedCookie(xauth: String, display: String) -> [UInt8]? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ornithopter-xauth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        guard run(xauth, ["-f", file.path, "generate", display, "MIT-MAGIC-COOKIE-1", "untrusted", "timeout", "1200"]) != nil else {
            return nil
        }
        return run(xauth, ["-f", file.path, "list", display]).flatMap { parseCookie(fromXauthList: $0) }
    }

    /// Output of a successful run, or nil.
    private static func run(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func connectLocalDisplay() -> Result<Int32, SetupError> {
        switch target {
        case .unixSocket(let path):
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return .failure(SetupError(message: String(cString: strerror(errno)))) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard path.utf8.count < capacity else {
                Darwin.close(descriptor)
                return .failure(SetupError(message: "Socket path too long: \(path)"))
            }
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: path.utf8)
                buffer[path.utf8.count] = 0
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else {
                let message = String(cString: strerror(errno))
                Darwin.close(descriptor)
                return .failure(SetupError(message: "\(path): \(message)"))
            }
            return .success(Self.prepared(descriptor))

        case .tcp(let host, let port):
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
                return .failure(SetupError(message: "Cannot resolve \(host)"))
            }
            defer { freeaddrinfo(list) }
            let descriptor = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
            guard descriptor >= 0, Darwin.connect(descriptor, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0 else {
                let message = String(cString: strerror(errno))
                if descriptor >= 0 { Darwin.close(descriptor) }
                return .failure(SetupError(message: "\(host):\(port): \(message)"))
            }
            return .success(Self.prepared(descriptor))
        }
    }

    private static func prepared(_ descriptor: Int32) -> Int32 {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        return descriptor
    }

    // MARK: - Connection setup rewriting

    enum SetupRewrite: Equatable {
        case needMoreData
        case rejected
        case rewritten([UInt8])
    }

    /// Checks the X11 connection setup a remote client sent with the fake
    /// cookie and swaps in the real one. Bytes after the setup are kept.
    static func rewriteSetup(_ data: [UInt8], fakeCookie: [UInt8], realCookie: [UInt8]) -> SetupRewrite {
        guard data.count >= 12 else { return .needMoreData }
        let bigEndian: Bool
        switch data[0] {
        case 0x42: bigEndian = true      // 'B'
        case 0x6C: bigEndian = false     // 'l'
        default: return .rejected
        }

        func read16(_ offset: Int) -> Int {
            bigEndian ? Int(data[offset]) << 8 | Int(data[offset + 1]) : Int(data[offset + 1]) << 8 | Int(data[offset])
        }
        func padded(_ length: Int) -> Int { (length + 3) & ~3 }

        let nameLength = read16(6)
        let dataLength = read16(8)
        let setupLength = 12 + padded(nameLength) + padded(dataLength)
        guard data.count >= setupLength else { return .needMoreData }

        let name = Array(data[12..<12 + nameLength])
        let cookieStart = 12 + padded(nameLength)
        let cookie = Array(data[cookieStart..<cookieStart + dataLength])
        guard name == Array("MIT-MAGIC-COOKIE-1".utf8), cookie == fakeCookie else { return .rejected }

        var result = Array(data[0..<6])
        let newLength = realCookie.count
        result += bigEndian ? [UInt8(nameLength >> 8), UInt8(nameLength & 0xFF)] : [UInt8(nameLength & 0xFF), UInt8(nameLength >> 8)]
        result += bigEndian ? [UInt8(newLength >> 8), UInt8(newLength & 0xFF)] : [UInt8(newLength & 0xFF), UInt8(newLength >> 8)]
        result += data[10..<12]
        result += data[12..<cookieStart]
        result += realCookie + [UInt8](repeating: 0, count: padded(newLength) - newLength)
        result += data[setupLength...]
        return .rewritten(result)
    }

    // MARK: - Bytes

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func bytes(fromHex hex: String) -> [UInt8]? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var result: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            result.append(byte)
            index = next
        }
        return result
    }

    private static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes
    }
}

/// Relays one forwarded X11 connection between an SSH channel and the local
/// X server. Used only on the connection thread.
nonisolated final class X11ChannelForward {
    let channel: OpaquePointer
    let localSocket: Int32
    private let forwarding: X11Forwarding
    private var setupDone = false
    private var setupBuffer: [UInt8] = []
    private var toLocal: [UInt8] = []
    private var toRemote: [UInt8] = []
    private var remoteEOF = false
    private var localEOF = false
    private var sentEOF = false

    init(channel: OpaquePointer, localSocket: Int32, forwarding: X11Forwarding) {
        self.channel = channel
        self.localSocket = localSocket
        self.forwarding = forwarding
    }

    var hasDataForLocal: Bool { !toLocal.isEmpty }
    var hasDataForRemote: Bool { !toRemote.isEmpty }

    /// Moves data both ways; returns false once the connection is finished.
    func service() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)

        // Channel -> X server
        while !remoteEOF {
            let count = buffer.withUnsafeMutableBufferPointer { pointer in
                pointer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: pointer.count) {
                    libssh2_channel_read_ex(channel, 0, $0, pointer.count)
                }
            }
            if count > 0 {
                if setupDone {
                    toLocal += buffer[0..<count]
                } else {
                    setupBuffer += buffer[0..<count]
                }
            } else if count == LIBSSH2_ERROR_EAGAIN || count == 0 {
                if libssh2_channel_eof(channel) != 0 { remoteEOF = true }
                break
            } else {
                return false
            }
        }

        if !setupDone {
            switch X11Forwarding.rewriteSetup(setupBuffer, fakeCookie: forwarding.fakeCookie, realCookie: forwarding.realCookie) {
            case .needMoreData:
                if remoteEOF { return false }
            case .rejected:
                return false
            case .rewritten(let bytes):
                setupDone = true
                toLocal = bytes
                setupBuffer = []
            }
        }

        while !toLocal.isEmpty {
            let written = toLocal.withUnsafeBytes { Darwin.write(localSocket, $0.baseAddress, $0.count) }
            if written > 0 {
                toLocal.removeFirst(written)
            } else if written < 0, errno == EAGAIN {
                break
            } else {
                return false
            }
        }

        // X server -> channel
        while !localEOF {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(localSocket, $0.baseAddress, $0.count) }
            if count > 0 {
                toRemote += buffer[0..<count]
            } else if count == 0 {
                localEOF = true
            } else if errno == EAGAIN {
                break
            } else {
                localEOF = true
            }
        }

        while !toRemote.isEmpty {
            let written = toRemote.withUnsafeBufferPointer { pointer in
                pointer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: pointer.count) {
                    libssh2_channel_write_ex(channel, 0, $0, pointer.count)
                }
            }
            if written > 0 {
                toRemote.removeFirst(written)
            } else if written == LIBSSH2_ERROR_EAGAIN {
                break
            } else {
                return false
            }
        }

        if localEOF, toRemote.isEmpty {
            if !sentEOF { sentEOF = libssh2_channel_send_eof(channel) != LIBSSH2_ERROR_EAGAIN }
            return !sentEOF
        }
        if remoteEOF, toLocal.isEmpty, setupDone {
            return false
        }
        return true
    }

    func close() {
        Darwin.close(localSocket)
        _ = libssh2_channel_close(channel)
        libssh2_channel_free(channel)
    }
}
