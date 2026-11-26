import Citadel
import CryptoKit
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - Harness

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

let keyDirectory = URL(fileURLWithPath: CommandLine.arguments[1])
func keyPath(_ name: String) -> String { keyDirectory.appendingPathComponent(name).path }
func publicKey(_ name: String) -> NIOSSHPublicKey {
    let text = try! String(contentsOfFile: keyPath(name + ".pub"), encoding: .utf8)
    let parts = text.split(separator: " ")
    return try! NIOSSHPublicKey(openSSHPublicKey: "\(parts[0]) \(parts[1])")
}

// MARK: - Test server

/// Accepts user "tester" with password "secret" or any key in `keys`.
final class ServerAuth: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    let keys: [NIOSSHPublicKey]
    init(keys: [NIOSSHPublicKey]) { self.keys = keys }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { [.password, .publicKey] }

    func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        guard request.username == "tester" else { return responsePromise.succeed(.failure) }
        switch request.request {
        case .password(let password):
            responsePromise.succeed(password.password == "secret" ? .success : .failure)
        case .publicKey(let key):
            responsePromise.succeed(keys.contains(key.publicKey) ? .success : .failure)
        default:
            responsePromise.succeed(.failure)
        }
    }
}

/// Session channel: `exec` runs a tiny command language; `shell` echoes input
/// as "echo:<bytes>" and reports window changes as "size:<cols>x<rows>".
final class ServerSession: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    var ptyTerm: String?
    var ptySize = (0, 0)

    func handlerAdded(context: ChannelHandlerContext) {
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let pty as SSHChannelRequestEvent.PseudoTerminalRequest:
            ptyTerm = pty.term
            ptySize = (pty.terminalCharacterWidth, pty.terminalRowHeight)
        case let exec as SSHChannelRequestEvent.ExecRequest:
            if exec.wantReply { context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
            let parts = exec.command.split(separator: " ", maxSplits: 1).map(String.init)
            switch parts.first {
            case "pty":
                send(context, "term=\(ptyTerm ?? "none") size=\(ptySize.0)x\(ptySize.1)\r\n")
                exit(context, 0)
            case "exit":
                exit(context, Int(parts.last!)!)
            default:
                send(context, "ran: \(exec.command)\r\n")
                exit(context, 0)
            }
        case let shell as SSHChannelRequestEvent.ShellRequest:
            if shell.wantReply { context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
            send(context, "welcome\r\n")
        case let change as SSHChannelRequestEvent.WindowChangeRequest:
            send(context, "size:\(change.terminalCharacterWidth)x\(change.terminalRowHeight)\r\n")
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = data.data else { return }
        let text = String(buffer: buffer)
        if text == "quit" {
            exit(context, 7)
        } else {
            send(context, "echo:\(text)")
        }
    }

    private func send(_ context: ChannelHandlerContext, _ text: String) {
        let buffer = context.channel.allocator.buffer(string: text)
        context.writeAndFlush(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: nil)
    }

    private func exit(_ context: ChannelHandlerContext, _ status: Int) {
        context.channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: status)).whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

let serverHostKey = NIOSSHPrivateKey(ed25519Key: .init())
let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
BuiltinSSHAlgorithms.registerOnce()

func startServer(keys: [NIOSSHPublicKey]) throws -> Channel {
    let auth = ServerAuth(keys: keys)
    return try ServerBootstrap(group: group)
        .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                    role: .server(.init(hostKeys: [serverHostKey], userAuthDelegate: auth)),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: { child, _ in
                        child.eventLoop.makeCompletedFuture { try child.pipeline.syncOperations.addHandler(ServerSession()) }
                    }
                ))
            }
        }
        .bind(host: "127.0.0.1", port: 0).wait()
}

// MARK: - Client runs

struct RunResult {
    var output = ""
    var status: Int32 = -1
    var message: String?
    var hostKeyAsked = false
}

@MainActor
func run(
    port: Int,
    username: String = "tester",
    offers: [NIOSSHUserAuthenticationOffer.Offer],
    command: String? = nil,
    trustHost: Bool = true,
    columns: Int = 80,
    rows: Int = 24,
    interact: ((BuiltinSSHConnection, String) -> Void)? = nil
) async -> RunResult {
    await withCheckedContinuation { continuation in
        var result = RunResult()
        var connection: BuiltinSSHConnection!
        connection = BuiltinSSHConnection(
            options: .init(host: "127.0.0.1", port: port, username: username, command: command, columns: columns, rows: rows),
            offers: offers,
            callbacks: .init(
                verifyHostKey: { _, completion in
                    result.hostKeyAsked = true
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

func knownHostsTests() throws {
    let key = String(openSSHPublicKey: serverHostKey.publicKey).split(separator: " ")
    let (type, blob) = (String(key[0]), String(key[1]))
    let other = String(String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey).split(separator: " ")[1])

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

    // Hash a file with ssh-keygen -H and check it is still matched.
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("known_hosts_\(UUID().uuidString)")
    try "example.com \(type) \(blob)\n[example.com]:2222 \(type) \(blob)\n".write(to: file, atomically: true, encoding: .utf8)
    let keygen = Process()
    keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    keygen.arguments = ["-H", "-f", file.path]
    keygen.standardOutput = FileHandle.nullDevice
    keygen.standardError = FileHandle.nullDevice
    try keygen.run()
    keygen.waitUntilExit()
    let hashed = try String(contentsOf: file, encoding: .utf8)
    check(hashed.hasPrefix("|1|"), "ssh-keygen hashed the test file")
    check(status("example.com", 22, hashed) == .trusted, "known_hosts hashed entry")
    check(status("example.com", 2222, hashed) == .trusted, "known_hosts hashed bracketed entry")
    check(status("other.com", 22, hashed) == .unknown, "known_hosts hashed entry for another host")
    try? FileManager.default.removeItem(at: file)
    try? FileManager.default.removeItem(atPath: file.path + ".old")

    let line = SSHKnownHosts.entryLine(host: "Example.com", port: 2200, keyType: type, keyBase64: blob)
    check(line == "[example.com]:2200 \(type) \(blob)", "known_hosts entry line", line)

    // Compare with ssh-keygen's own fingerprint.
    let pub = FileManager.default.temporaryDirectory.appendingPathComponent("hostkey_\(UUID().uuidString).pub")
    try "\(type) \(blob) host\n".write(to: pub, atomically: true, encoding: .utf8)
    let fingerprint = Process()
    let pipe = Pipe()
    fingerprint.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    fingerprint.arguments = ["-l", "-f", pub.path]
    fingerprint.standardOutput = pipe
    try fingerprint.run()
    fingerprint.waitUntilExit()
    let expected = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ")[1]
    check(SSHKnownHosts.fingerprint(keyBase64: blob) == String(expected), "fingerprint matches ssh-keygen", "\(SSHKnownHosts.fingerprint(keyBase64: blob) ?? "nil") vs \(expected)")
    try? FileManager.default.removeItem(at: pub)
}

func keyLoaderTests() {
    func info(_ name: String) -> SSHPrivateKeyLoader.KeyFileInfo? {
        SSHPrivateKeyLoader.info(ofKeyText: try! String(contentsOfFile: keyPath(name), encoding: .utf8))
    }
    check(info("id_ed25519") == .init(keyType: "ssh-ed25519", isEncrypted: false), "key info ed25519")
    check(info("id_ed25519_enc") == .init(keyType: "ssh-ed25519", isEncrypted: true), "key info encrypted ed25519")
    check(info("id_rsa") == .init(keyType: "ssh-rsa", isEncrypted: false), "key info rsa")
    check(info("id_ecdsa")?.keyType == "ecdsa-sha2-nistp256", "key info OpenSSH ecdsa")
    check(info("id_ecdsa_pem") == .init(keyType: nil, isEncrypted: false), "key info PEM ecdsa")

    func loads(_ name: String, _ passphrase: String? = nil) -> NIOSSHPrivateKey? {
        try? SSHPrivateKeyLoader.load(path: keyPath(name), passphrase: passphrase)
    }
    check(loads("id_ed25519")?.publicKey == publicKey("id_ed25519"), "load ed25519 key")
    check(loads("id_ed25519_enc", "pass phrase")?.publicKey == publicKey("id_ed25519_enc"), "load encrypted ed25519 key")
    check(loads("id_ecdsa")?.publicKey == publicKey("id_ecdsa"), "load OpenSSH ecdsa key")
    check(loads("id_ecdsa384")?.publicKey == publicKey("id_ecdsa384"), "load OpenSSH ecdsa P-384 key")
    check(loads("id_ecdsa521")?.publicKey == publicKey("id_ecdsa521"), "load OpenSSH ecdsa P-521 key")
    check(loads("id_rsa") != nil, "load rsa key")

    do {
        _ = try SSHPrivateKeyLoader.load(path: keyPath("id_ed25519_enc"), passphrase: "wrong")
        check(false, "wrong passphrase is rejected")
    } catch {
        check(error.localizedDescription.contains("Incorrect passphrase"), "wrong passphrase is rejected", error.localizedDescription)
    }
    do {
        _ = try SSHPrivateKeyLoader.load(path: keyPath("id_ecdsa_enc"), passphrase: "pass phrase")
        check(false, "encrypted ecdsa reports unsupported")
    } catch {
        check(error.localizedDescription.contains("Unsupported private key format"), "encrypted ecdsa reports unsupported", error.localizedDescription)
    }
}

@MainActor
func connectionTests() async throws {
    let rsaPublic = (try? SSHPrivateKeyLoader.load(path: keyPath("id_rsa"), passphrase: nil))!.publicKey
    let server = try startServer(keys: [publicKey("id_ed25519"), publicKey("id_ecdsa"), rsaPublic])
    let port = server.localAddress!.port!
    let password: [NIOSSHUserAuthenticationOffer.Offer] = [.password(.init(password: "secret"))]

    var result = await run(port: port, offers: password, command: "hello world")
    check(result.output == "ran: hello world\r\n" && result.status == 0 && result.message == nil, "password auth runs a command", "\(result)")
    check(result.hostKeyAsked, "host key callback is asked")

    result = await run(port: port, offers: password, command: "pty", columns: 132, rows: 40)
    check(result.output == "term=xterm-256color size=132x40\r\n", "pty request carries term and size", result.output)

    result = await run(port: port, offers: password, command: "exit 3")
    check(result.status == 3 && result.message == nil, "remote exit status is reported", "\(result)")

    result = await run(port: port, offers: [.password(.init(password: "nope"))], command: "x")
    check(result.status == 255 && result.message?.contains("Permission denied") == true, "wrong password fails", "\(result)")

    result = await run(port: port, username: "someone", offers: password, command: "x")
    check(result.status == 255 && result.message?.contains("Permission denied") == true, "wrong user fails", "\(result)")

    result = await run(port: port, offers: password, command: "x", trustHost: false)
    check(result.status == 255 && result.message == "Host key verification failed.", "rejected host key stops", "\(result)")

    let ed25519 = try SSHPrivateKeyLoader.load(path: keyPath("id_ed25519"), passphrase: nil)
    result = await run(port: port, offers: [.privateKey(.init(privateKey: ed25519))], command: "key")
    check(result.output == "ran: key\r\n" && result.status == 0, "ed25519 key auth", "\(result)")

    let ecdsa = try SSHPrivateKeyLoader.load(path: keyPath("id_ecdsa"), passphrase: nil)
    result = await run(port: port, offers: [.privateKey(.init(privateKey: ecdsa))], command: "key")
    check(result.status == 0, "ecdsa key auth", "\(result)")

    let rsa = try SSHPrivateKeyLoader.load(path: keyPath("id_rsa"), passphrase: nil)
    result = await run(port: port, offers: [.privateKey(.init(privateKey: rsa))], command: "key")
    check(result.status == 0, "rsa key auth", "\(result)")

    let stranger = NIOSSHPrivateKey(ed25519Key: .init())
    result = await run(port: port, offers: [.privateKey(.init(privateKey: stranger)), .password(.init(password: "secret"))], command: "fallback")
    check(result.output == "ran: fallback\r\n" && result.status == 0, "falls back to the next offer", "\(result)")

    // Interactive shell: input is echoed, resize is reported, "quit" exits 7.
    var step = 0
    result = await run(port: port, offers: password) { connection, output in
        switch step {
        case 0 where output.hasSuffix("welcome\r\n"):
            step = 1
            connection.write(Array("abc".utf8)[...])
        case 1 where output.hasSuffix("echo:abc"):
            step = 2
            connection.resize(columns: 100, rows: 30)
        case 2 where output.hasSuffix("size:100x30\r\n"):
            step = 3
            connection.write(Array("quit".utf8)[...])
        default:
            break
        }
    }
    check(step == 3 && result.status == 7, "shell input, resize and exit", "\(step) \(result)")

    // close() ends the session without reporting an exit.
    var exited = false
    let closing = BuiltinSSHConnection(
        options: .init(host: "127.0.0.1", port: port, username: "tester", command: nil, columns: 80, rows: 24),
        offers: password,
        callbacks: .init(verifyHostKey: { $1(true) }, onData: { _ in }, onExit: { _, _ in exited = true })
    )
    closing.start()
    try await Task.sleep(nanoseconds: 500_000_000)
    closing.close()
    try await Task.sleep(nanoseconds: 500_000_000)
    check(!exited, "close() does not report an exit")

    // Nothing listens on the closed port.
    try await server.close()
    result = await run(port: port, offers: password, command: "x")
    check(result.status == 255 && result.message?.contains("Connection refused") == true, "refused connection is reported", "\(result)")

}

try knownHostsTests()
keyLoaderTests()
try await connectionTests()
print(failures == 0 ? "PASS: \(checks) built-in SSH checks" : "FAIL: \(failures) of \(checks) built-in SSH checks failed")
exit(failures == 0 ? 0 : 1)
