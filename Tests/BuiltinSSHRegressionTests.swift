import Darwin
import Foundation

// Runs the libssh2 client against a real OpenSSH server (/usr/sbin/sshd as
// the current user on a local port). The runner script prepares keys and the
// server; its directory is the first argument.

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if condition {
        print("ok   \(name)")
    } else {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
nonisolated let sshPort = Int(CommandLine.arguments[2])!
func fixturePath(_ name: String) -> String { fixture.appendingPathComponent(name).path }
func fixtureText(_ name: String) -> String { try! String(contentsOfFile: fixturePath(name), encoding: .utf8) }
let username = String(cString: getpwuid(getuid())!.pointee.pw_name)

// MARK: - Unit checks

func knownHostsChecks() throws {
    let parts = fixtureText("hostkey.pub").split(separator: " ")
    let (type, blob) = (String(parts[0]), String(parts[1]))
    let other = String(fixtureText("id_ed25519.pub").split(separator: " ")[1])

    func status(_ host: String, _ port: Int, _ text: String) -> SSHKnownHosts.Status {
        SSHKnownHosts.status(host: host, port: port, keyType: type, keyBase64: blob, contents: [text])
    }

    check(status("example.com", 22, "example.com \(type) \(blob)\n") == .trusted, "known_hosts plain entry")
    check(status("Example.COM", 22, "example.com \(type) \(blob)") == .trusted, "known_hosts host is case-insensitive")
    check(status("example.com", 2222, "example.com \(type) \(blob)") == .unknown, "known_hosts bare entry is port 22 only")
    check(status("example.com", 2222, "[example.com]:2222 \(type) \(blob)") == .trusted, "known_hosts bracketed port entry")
    check(status("b.example.com", 22, "a.example.com,b.example.com \(type) \(blob)") == .trusted, "known_hosts comma-separated hosts")
    check(status("x.example.com", 22, "*.example.com \(type) \(blob)") == .trusted, "known_hosts wildcard")
    check(status("bad.example.com", 22, "*.example.com,!bad.example.com \(type) \(blob)") == .unknown, "known_hosts negated pattern")
    check(status("example.com", 22, "example.com \(type) \(other)") == .changed, "known_hosts changed key")
    check(status("example.com", 22, "example.com ssh-rsa AAAA\nexample.com \(type) \(blob)") == .trusted, "known_hosts other key type ignored")
    check(status("example.com", 22, "@revoked example.com \(type) \(blob)\nexample.com \(type) \(blob)") == .changed, "known_hosts revoked key")
    check(status("example.com", 22, "# example.com \(type) \(blob)\n\n") == .unknown, "known_hosts comment ignored")
    check(SSHKnownHosts.keyTypes(host: "example.com", port: 22, contents: ["example.com ssh-rsa AAAA\nother.com ssh-dss AAAA\nexample.com \(type) \(blob)"]) == ["ssh-rsa", type],
          "known_hosts key types for a host")

    // Hash a file with ssh-keygen -H and check it is still matched.
    let file = fixture.appendingPathComponent("known_hosts_hashed")
    try "example.com \(type) \(blob)\n[example.com]:2222 \(type) \(blob)\n".write(to: file, atomically: true, encoding: .utf8)
    _ = run("/usr/bin/ssh-keygen", ["-H", "-f", file.path])
    let hashed = try String(contentsOf: file, encoding: .utf8)
    check(hashed.hasPrefix("|1|"), "ssh-keygen hashed the test file")
    check(status("example.com", 22, hashed) == .trusted, "known_hosts hashed entry")
    check(status("example.com", 2222, hashed) == .trusted, "known_hosts hashed bracketed entry")
    check(status("other.com", 22, hashed) == .unknown, "known_hosts hashed entry for another host")

    let line = SSHKnownHosts.entryLine(host: "Example.com", port: 2200, keyType: type, keyBase64: blob)
    check(line == "[example.com]:2200 \(type) \(blob)", "known_hosts entry line", line)

    let expected = run("/usr/bin/ssh-keygen", ["-l", "-f", fixturePath("hostkey.pub")]).split(separator: " ")[1]
    check(SSHKnownHosts.fingerprint(keyBase64: blob) == String(expected), "fingerprint matches ssh-keygen")
}

func keyInfoChecks() {
    func info(_ name: String) -> SSHPrivateKeyLoader.KeyFileInfo? { SSHPrivateKeyLoader.info(ofKeyText: fixtureText(name)) }
    check(info("id_ed25519") == .init(keyType: "ssh-ed25519", isEncrypted: false), "key info ed25519")
    check(info("id_ed25519_enc") == .init(keyType: "ssh-ed25519", isEncrypted: true), "key info encrypted ed25519")
    check(info("id_rsa") == .init(keyType: "ssh-rsa", isEncrypted: false), "key info rsa")
    check(info("id_ecdsa")?.keyType == "ecdsa-sha2-nistp256", "key info ecdsa")
    check(info("id_ecdsa_pem") == .init(keyType: nil, isEncrypted: false), "key info PEM ecdsa")
}

func x11UnitChecks() {
    let fake: [UInt8] = Array(0..<16)
    let real: [UInt8] = Array(100..<116)
    func setup(bigEndian: Bool, cookie: [UInt8], name: String = "MIT-MAGIC-COOKIE-1", extra: [UInt8] = []) -> [UInt8] {
        func u16(_ value: Int) -> [UInt8] { bigEndian ? [UInt8(value >> 8), UInt8(value & 0xFF)] : [UInt8(value & 0xFF), UInt8(value >> 8)] }
        let nameBytes = Array(name.utf8)
        var bytes: [UInt8] = [bigEndian ? 0x42 : 0x6C, 0] + u16(11) + u16(0) + u16(nameBytes.count) + u16(cookie.count) + [0, 0]
        bytes += nameBytes + [UInt8](repeating: 0, count: (4 - nameBytes.count % 4) % 4)
        bytes += cookie + [UInt8](repeating: 0, count: (4 - cookie.count % 4) % 4)
        return bytes + extra
    }

    check(X11Forwarding.rewriteSetup(setup(bigEndian: false, cookie: fake, extra: [9, 9]), fakeCookie: fake, realCookie: real)
          == .rewritten(setup(bigEndian: false, cookie: real, extra: [9, 9])), "X11 setup rewrite, little endian")
    check(X11Forwarding.rewriteSetup(setup(bigEndian: true, cookie: fake), fakeCookie: fake, realCookie: real)
          == .rewritten(setup(bigEndian: true, cookie: real)), "X11 setup rewrite, big endian")
    check(X11Forwarding.rewriteSetup(setup(bigEndian: false, cookie: fake), fakeCookie: fake, realCookie: Array(1...20))
          == .rewritten(setup(bigEndian: false, cookie: Array(1...20))), "X11 setup rewrite, longer real cookie")
    check(X11Forwarding.rewriteSetup(Array(setup(bigEndian: false, cookie: fake).prefix(20)), fakeCookie: fake, realCookie: real)
          == .needMoreData, "X11 setup waits for more data")
    check(X11Forwarding.rewriteSetup(setup(bigEndian: false, cookie: real), fakeCookie: fake, realCookie: real)
          == .rejected, "X11 setup with the wrong cookie is rejected")
    check(X11Forwarding.rewriteSetup(setup(bigEndian: false, cookie: fake, name: "XDM-AUTHORIZATION-1"), fakeCookie: fake, realCookie: real)
          == .rejected, "X11 setup with another protocol is rejected")

    let launchd = X11Forwarding.parse(display: "/private/tmp/com.apple.launchd.abc/org.xquartz:0")
    check(launchd?.target == .unixSocket("/private/tmp/com.apple.launchd.abc/org.xquartz:0") && launchd?.xauthDisplay == "unix:0",
          "DISPLAY launchd socket")
    let local = X11Forwarding.parse(display: ":1.2")
    check(local?.target == .unixSocket("/tmp/.X11-unix/X1") && local?.screen == 2, "DISPLAY :1.2")
    check(X11Forwarding.parse(display: "localhost:10.0")?.target == .tcp(host: "localhost", port: 6010), "DISPLAY host:10.0")
    check(X11Forwarding.parse(display: "nonsense") == nil, "DISPLAY without a number")
    check(X11Forwarding.parseCookie(fromXauthList: "host/unix:0  MIT-MAGIC-COOKIE-1  000102ff\n") == [0, 1, 2, 255], "xauth list cookie")
}

// MARK: - Connections

struct RunResult {
    var output = ""
    var status: Int32 = -1
    var message: String?
    var hostKey: (type: String, base64: String)?
}

@MainActor
func connect(
    _ credentials: [BuiltinSSHConnection.Credential],
    command: String? = nil,
    port: Int = sshPort,
    trustHost: Bool = true,
    columns: Int = 80,
    rows: Int = 24,
    x11: X11Forwarding? = nil,
    interact: ((BuiltinSSHConnection, String) -> Void)? = nil
) async -> RunResult {
    await withCheckedContinuation { continuation in
        var result = RunResult()
        var connection: BuiltinSSHConnection!
        connection = BuiltinSSHConnection(
            options: .init(host: "127.0.0.1", port: port, username: username, command: command, columns: columns, rows: rows, x11: x11),
            credentials: credentials,
            callbacks: .init(
                verifyHostKey: { type, base64, completion in
                    result.hostKey = (type, base64)
                    completion(trustHost)
                },
                onData: { bytes in
                    result.output += String(decoding: bytes, as: UTF8.self)
                    interact?(connection, result.output)
                },
                onExit: { status, message in
                    result.status = status
                    result.message = message
                    continuation.resume(returning: result)
                }
            )
        )
        connection.start()
    }
}

func key(_ name: String, passphrase: String? = nil) -> BuiltinSSHConnection.Credential {
    .privateKey(name: name, contents: FileManager.default.contents(atPath: fixturePath(name))!, passphrase: passphrase)
}

@MainActor
func connectionChecks() async throws {
    var result = await connect([key("id_ed25519")], command: "echo hello")
    check(result.output == "hello\r\n" && result.status == 0 && result.message == nil, "ed25519 key runs a command", "\(result)")
    let hostKey = fixtureText("hostkey.pub").split(separator: " ")
    check(result.hostKey?.type == String(hostKey[0]) && result.hostKey?.base64 == String(hostKey[1]), "host key is the server's key")

    result = await connect([key("id_ed25519")], command: "exit 3")
    check(result.status == 3 && result.message == nil, "remote exit status is reported", "\(result)")

    result = await connect([key("id_ed25519")], command: "stty size; echo $TERM", columns: 132, rows: 40)
    check(result.output == "40 132\r\nxterm-256color\r\n", "pty size and TERM", result.output)

    result = await connect([key("id_ed25519_enc", passphrase: "pass phrase")], command: "echo enc")
    check(result.output == "enc\r\n" && result.status == 0, "encrypted ed25519 key", "\(result)")

    result = await connect([key("id_ed25519_enc", passphrase: "wrong")], command: "echo enc")
    check(result.status == 255 && result.message?.contains("Cannot use key id_ed25519_enc") == true, "wrong passphrase is reported", "\(result)")

    result = await connect([key("id_rsa")], command: "echo rsa")
    check(result.output == "rsa\r\n" && result.status == 0, "rsa key with rsa-sha2 signatures", "\(result)")

    result = await connect([key("id_ecdsa")], command: "echo ecdsa")
    check(result.output == "ecdsa\r\n" && result.status == 0, "ecdsa key", "\(result)")

    result = await connect([key("id_ecdsa_pem")], command: "echo pem")
    check(result.output == "pem\r\n" && result.status == 0, "PEM ecdsa key", "\(result)")

    result = await connect([key("id_unknown")], command: "x")
    check(result.status == 255 && result.message?.contains("Permission denied (publickey)") == true, "unknown key is denied", "\(result)")

    result = await connect([key("id_unknown"), key("id_ed25519")], command: "echo next")
    check(result.output == "next\r\n", "falls back to the next key", "\(result)")

    result = await connect([.agent], command: "echo agent")
    check(result.output == "agent\r\n" && result.status == 0, "ssh-agent identity", "\(result)")

    result = await connect([key("id_ed25519")], command: "x", trustHost: false)
    check(result.status == 255 && result.message == "Host key verification failed.", "rejected host key stops", "\(result)")

    // Interactive shell: run a command, resize, then exit with a status.
    var step = 0
    result = await connect([key("id_ed25519")]) { connection, output in
        switch step {
        case 0:
            step = 1
            connection.write(Array("echo marker$((40+2))\n".utf8)[...])
        case 1 where output.contains("marker42"):
            step = 2
            connection.resize(columns: 100, rows: 30)
            connection.write(Array("stty size\n".utf8)[...])
        case 2 where output.contains("30 100"):
            step = 3
            connection.write(Array("exit 7\n".utf8)[...])
        default:
            break
        }
    }
    check(step == 3 && result.status == 7, "shell input, resize and exit status", "step \(step) \(result)")

    // close() ends the session without reporting an exit.
    var exited = false
    let closing = BuiltinSSHConnection(
        options: .init(host: "127.0.0.1", port: sshPort, username: username, command: "sleep 30", columns: 80, rows: 24, x11: nil),
        credentials: [key("id_ed25519")],
        callbacks: .init(verifyHostKey: { $2(true) }, onData: { _ in }, onExit: { _, _ in exited = true })
    )
    closing.start()
    try await Task.sleep(nanoseconds: 1_500_000_000)
    closing.close()
    try await Task.sleep(nanoseconds: 1_000_000_000)
    check(!exited, "close() does not report an exit")

    result = await connect([key("id_ed25519")], command: "x", port: 1)
    check(result.status == 255 && result.message?.contains("Connection refused") == true, "refused connection is reported", "\(result)")
}

/// A fake X server on a Unix socket: checks the real cookie and answers with
/// the bytes it received after the setup.
func startFakeXServer(path: String, realCookie: [UInt8]) -> Int32 {
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: path.utf8)
        buffer[path.utf8.count] = 0
    }
    _ = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    listen(listener, 4)

    Thread.detachNewThread {
        let client = accept(listener, nil, nil)
        var received: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while received.count < 48 + 5 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            received += buffer[0..<count]
        }
        // 12-byte header + padded name (20) + padded cookie (16) = 48.
        let cookieOK = received.count >= 48 && Array(received[32..<48]) == realCookie
        let reply = cookieOK ? "x11-ok:" + String(decoding: received[48...], as: UTF8.self) + "\n" : "x11-bad-cookie\n"
        _ = reply.withCString { write(client, $0, strlen($0)) }
        close(client)
    }
    return listener
}

@MainActor
func x11Checks() async {
    let fake: [UInt8] = (0..<16).map { _ in UInt8.random(in: 0...255) }
    let real: [UInt8] = (0..<16).map { _ in UInt8.random(in: 0...255) }
    let socketPath = fixturePath("X0")
    let listener = startFakeXServer(path: socketPath, realCookie: real)
    defer { close(listener) }

    let forwarding = X11Forwarding(target: .unixSocket(socketPath), screen: 0, fakeCookie: fake, realCookie: real)
    // The remote client connects to the proxy display sshd set up, sends a
    // setup packet carrying the fake cookie plus "hello", and prints the reply.
    let script = """
    import os, socket, struct, sys
    host, display = os.environ["DISPLAY"].rsplit(":", 1)
    s = socket.create_connection((host or "127.0.0.1", 6000 + int(display.split(".")[0])))
    name = b"MIT-MAGIC-COOKIE-1"
    cookie = bytes.fromhex(sys.argv[1])
    s.sendall(b"l\\0" + struct.pack("<HHHH", 11, 0, len(name), len(cookie)) + b"\\0\\0" + name + b"\\0\\0" + cookie + b"hello")
    print(s.recv(100).decode().strip())
    """
    let command = "echo DISPLAY=$DISPLAY; /usr/bin/python3 -c '\(script)' \(X11Forwarding.hex(fake))"
    let result = await connect([key("id_ed25519")], command: command, x11: forwarding)
    check(result.output.contains("DISPLAY=localhost:30.0"), "sshd set DISPLAY for X11 forwarding", result.output)
    check(result.output.contains("x11-ok:hello"), "X11 connection is forwarded with the real cookie", result.output)
}

/// Opt-in: a real X client on the server side reaches the running XQuartz
/// through the forwarded display, using the cookie from the local xauth.
@MainActor
func xquartzChecks() async {
    let prepared = X11Forwarding.prepare(trusted: true)
    guard let forwarding = prepared.forwarding else {
        check(false, "XQuartz display is found", prepared.warning ?? "")
        return
    }
    check(prepared.warning == nil, "XQuartz cookie is read with xauth", prepared.warning ?? "")
    let result = await connect([key("id_ed25519")], command: "/opt/X11/bin/xdpyinfo | /usr/bin/grep -m1 'vendor string'", x11: forwarding)
    check(result.output.contains("vendor string:") && result.status == 0, "xdpyinfo reaches XQuartz over X11 forwarding", result.output)
}

func run(_ executable: String, _ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try! process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

@main
struct BuiltinSSHRegressionTests {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        try knownHostsChecks()
        keyInfoChecks()
        x11UnitChecks()
        try await connectionChecks()
        await x11Checks()
        if CommandLine.arguments.count > 3, CommandLine.arguments[3] == "xquartz" {
            await xquartzChecks()
        }
        print(failures == 0 ? "PASS: \(checks) built-in SSH checks" : "FAIL: \(failures) of \(checks) built-in SSH checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}
