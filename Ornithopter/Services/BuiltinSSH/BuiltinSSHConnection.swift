//
//  BuiltinSSHConnection.swift
//  Ornithopter
//

import CLibssh2
import Darwin
import Foundation

/// One interactive SSH session over libssh2: a pty plus a shell or a command,
/// with optional X11 forwarding. All libssh2 calls run on the connection's
/// own thread; callbacks run on the main queue.
nonisolated final class BuiltinSSHConnection: @unchecked Sendable {
    struct Options {
        var host: String
        var port: Int
        var username: String
        var command: String?
        var terminalType = "xterm-256color"
        var columns: Int
        var rows: Int
        var x11: X11Forwarding?
    }

    enum Credential {
        case password(String)
        /// Private key file contents, as OpenSSH writes them.
        case privateKey(name: String, contents: Data, passphrase: String?)
        /// Identities held by the ssh-agent at `SSH_AUTH_SOCK`.
        case agent
    }

    struct Callbacks {
        /// Decides whether to trust the server's key; call the completion with the decision.
        var verifyHostKey: @MainActor (_ keyType: String, _ keyBase64: String, _ completion: @escaping (Bool) -> Void) -> Void
        var onData: @MainActor ([UInt8]) -> Void
        /// The remote exit status, or 255 with a message when the connection failed.
        var onExit: @MainActor (_ status: Int32, _ message: String?) -> Void
        /// The shell or command started on the server.
        var onConnected: (@MainActor () -> Void)? = nil
        /// macOS Local Network privacy is holding up the connection.
        var onLocalNetwork: (@MainActor (LocalNetworkEvent) -> Void)? = nil
    }

    enum LocalNetworkEvent {
        /// Access is off for now; the connection waits for the user to allow it.
        case waiting
        /// Access stayed off and the connection failed.
        case denied
    }

    private let options: Options
    private let credentials: [Credential]
    private let callbacks: Callbacks

    private let lock = NSLock()
    private var pendingInput: [UInt8] = []
    private var pendingSize: (columns: Int, rows: Int)?
    private var isClosed = false
    private var socketDescriptor: Int32 = -1
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1

    // Owned by the connection thread.
    private var session: OpaquePointer?
    private var x11Forwards: [X11ChannelForward] = []
    private var exitMessage: String?
    private var keyboardInteractivePassword: String?

    init(options: Options, credentials: [Credential], callbacks: Callbacks) {
        self.options = options
        self.credentials = credentials
        self.callbacks = callbacks
    }

    func start() {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else {
            report(status: 255, message: "Cannot create a pipe: \(String(cString: strerror(errno)))")
            return
        }
        wakeRead = fds[0]
        wakeWrite = fds[1]
        _ = fcntl(wakeRead, F_SETFL, fcntl(wakeRead, F_GETFL) | O_NONBLOCK)
        _ = fcntl(wakeWrite, F_SETFL, fcntl(wakeWrite, F_GETFL) | O_NONBLOCK)

        let thread = Thread { [self] in run() }
        thread.name = "Ornithopter SSH \(options.host)"
        thread.start()
    }

    func write(_ bytes: ArraySlice<UInt8>) {
        lock.withLock { pendingInput.append(contentsOf: bytes) }
        wake()
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        lock.withLock { pendingSize = (columns, rows) }
        wake()
    }

    /// Closes the session without reporting an exit.
    func close() {
        let descriptor = lock.withLock { () -> Int32 in
            isClosed = true
            return socketDescriptor
        }
        // Unblocks a connect, handshake or authentication still in progress.
        if descriptor >= 0 { Darwin.shutdown(descriptor, SHUT_RDWR) }
        wake()
    }

    private var closed: Bool { lock.withLock { isClosed } }

    private func wake() {
        var byte: UInt8 = 1
        _ = Darwin.write(wakeWrite, &byte, 1)
    }

    // MARK: - Connection thread

    private func run() {
        BuiltinSSHLibrary.initializeOnce()
        let result = connectAndRun()
        teardown()
        if let (status, message) = result, !closed {
            report(status: status, message: message)
        }
    }

    /// Returns the exit to report, or nil when the session was closed locally.
    private func connectAndRun() -> (Int32, String?)? {
        let descriptor: Int32
        var checkedLocalNetwork = false
        connecting: while true {
            switch Self.connectSocket(host: options.host, port: options.port) {
            case .success(let value):
                descriptor = value
                break connecting
            case .failure(let error):
                if closed { return nil }
                // Local Network privacy makes connections to the local
                // network fail this way until the user allows access.
                guard [EHOSTUNREACH, ENETUNREACH].contains(error.code), !checkedLocalNetwork else {
                    return (255, error.message)
                }
                checkedLocalNetwork = true
                let outcome = LocalNetworkAccess.waitForAccess(
                    host: options.host,
                    port: options.port,
                    timeout: 10,
                    isCancelled: { closed },
                    onWaiting: { notifyLocalNetwork(.waiting) }
                )
                switch outcome {
                case .reachable:
                    continue connecting
                case .denied:
                    if closed { return nil }
                    notifyLocalNetwork(.denied)
                    return (255, error.message)
                case .unreachable:
                    return closed ? nil : (255, error.message)
                }
            }
        }
        lock.withLock { socketDescriptor = descriptor }
        if closed { return nil }

        guard let session = libssh2_session_init_ex(nil, nil, nil, Unmanaged.passUnretained(self).toOpaque()) else {
            return (255, "Cannot start an SSH session.")
        }
        self.session = session

        // Setup runs in blocking mode with a timeout; close() unblocks it.
        libssh2_session_set_blocking(session, 1)
        libssh2_session_set_timeout(session, 20_000)
        preferKnownHostKeyTypes(session)

        if libssh2_session_handshake(session, descriptor) != 0 {
            return closed ? nil : (255, "Unable to negotiate with \(options.host): \(lastError())")
        }

        guard verifyHostKey(session) else {
            return closed ? nil : (255, "Host key verification failed.")
        }

        if let failure = authenticate(session) {
            return closed ? nil : (255, failure)
        }

        guard let channel = libssh2_channel_open_ex(session, "session", 7, 2 * 1024 * 1024, 32_768, nil, 0) else {
            return closed ? nil : (255, "Cannot open a session: \(lastError())")
        }
        defer {
            libssh2_session_set_blocking(session, 0)
            _ = libssh2_channel_close(channel)
            libssh2_channel_free(channel)
        }

        if let x11 = options.x11 {
            _ = libssh2_session_callback_set2(session, LIBSSH2_CALLBACK_X11, unsafeBitCast(x11OpenCallback, to: (@convention(c) () -> Void).self))
            if libssh2_channel_x11_req_ex(channel, 0, "MIT-MAGIC-COOKIE-1", x11.fakeCookieHex, x11.screen) != 0 {
                deliverText("X11 forwarding request failed on channel 0\r\n")
            }
        }

        let term = options.terminalType
        if libssh2_channel_request_pty_ex(channel, term, UInt32(term.utf8.count), nil, 0,
                                          Int32(options.columns), Int32(options.rows), 0, 0) != 0 {
            deliverText("PTY allocation request failed on channel 0\r\n")
        }

        let started: Int32
        if let command = options.command {
            started = libssh2_channel_process_startup(channel, "exec", 4, command, UInt32(command.utf8.count))
        } else {
            started = libssh2_channel_process_startup(channel, "shell", 5, nil, 0)
        }
        guard started == 0 else {
            return closed ? nil : (255, "The server refused to start a session: \(lastError())")
        }

        if let onConnected = callbacks.onConnected {
            DispatchQueue.main.async { MainActor.assumeIsolated { onConnected() } }
        }
        libssh2_session_set_blocking(session, 0)
        libssh2_keepalive_config(session, 1, 30)
        return pump(session: session, channel: channel, socket: descriptor)
    }

    private func pump(session: OpaquePointer, channel: OpaquePointer, socket: Int32) -> (Int32, String?)? {
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        var input: [UInt8] = []

        while true {
            if closed { return nil }

            // Input from the terminal view.
            input.append(contentsOf: lock.withLock { () -> [UInt8] in
                defer { pendingInput.removeAll(keepingCapacity: true) }
                return pendingInput
            })
            while !input.isEmpty {
                let written = input.withUnsafeBufferPointer { pointer in
                    pointer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: pointer.count) {
                        libssh2_channel_write_ex(channel, 0, $0, pointer.count)
                    }
                }
                if written > 0 {
                    input.removeFirst(written)
                } else if written == LIBSSH2_ERROR_EAGAIN {
                    break
                } else {
                    return (255, "Write failed: \(lastError())")
                }
            }

            if let size = lock.withLock({ pendingSize }) {
                let result = libssh2_channel_request_pty_size_ex(channel, Int32(size.columns), Int32(size.rows), 0, 0)
                if result != LIBSSH2_ERROR_EAGAIN {
                    lock.withLock {
                        if let current = pendingSize, current == size { pendingSize = nil }
                    }
                }
            }

            // Output: stdout and stderr both go to the terminal.
            for stream in [Int32(0), SSH_EXTENDED_DATA_STDERR] {
                while true {
                    let count = buffer.withUnsafeMutableBufferPointer { pointer in
                        pointer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: pointer.count) {
                            libssh2_channel_read_ex(channel, stream, $0, pointer.count)
                        }
                    }
                    if count > 0 {
                        deliver(Array(buffer[0..<count]))
                    } else if count == 0 || count == LIBSSH2_ERROR_EAGAIN {
                        break
                    } else {
                        return (255, "Connection to \(options.host) closed: \(lastError())")
                    }
                }
            }

            serviceX11()

            if libssh2_channel_eof(channel) != 0 {
                // The exit status can follow EOF; it is complete once the channel closes.
                libssh2_session_set_blocking(session, 1)
                libssh2_session_set_timeout(session, 5_000)
                _ = libssh2_channel_close(channel)
                _ = libssh2_channel_wait_closed(channel)
                return (exitStatus(channel), exitMessage)
            }

            var keepaliveSeconds: Int32 = 30
            if libssh2_keepalive_send(session, &keepaliveSeconds) != 0,
               libssh2_session_last_errno(session) != LIBSSH2_ERROR_EAGAIN {
                return (255, "Connection to \(options.host) closed: \(lastError())")
            }

            wait(socket: socket, session: session, pendingInput: !input.isEmpty, timeoutSeconds: keepaliveSeconds)
        }
    }

    private func wait(socket: Int32, session: OpaquePointer, pendingInput: Bool, timeoutSeconds: Int32) {
        let directions = libssh2_session_block_directions(session)
        var socketEvents = Int16(POLLIN)
        if directions & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 || pendingInput { socketEvents |= Int16(POLLOUT) }

        var fds = [pollfd(fd: socket, events: socketEvents, revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
        for forward in x11Forwards {
            let events = Int16(POLLIN) | (forward.hasDataForLocal ? Int16(POLLOUT) : 0)
            fds.append(pollfd(fd: forward.localSocket, events: events, revents: 0))
        }

        // Pending X11 data for the server is retried at least every 50 ms.
        let waitingOnServer = x11Forwards.contains { $0.hasDataForRemote }
        let timeout = waitingOnServer ? 50 : max(1, min(Int(timeoutSeconds), 30)) * 1000
        _ = poll(&fds, nfds_t(fds.count), Int32(timeout))
        if fds[1].revents != 0 {
            var drain = [UInt8](repeating: 0, count: 64)
            while Darwin.read(wakeRead, &drain, drain.count) > 0 {}
        }
    }

    private func exitStatus(_ channel: OpaquePointer) -> Int32 {
        var signal: UnsafeMutablePointer<CChar>?
        var signalLength = 0
        if libssh2_channel_get_exit_signal(channel, &signal, &signalLength, nil, nil, nil, nil) == 0, let signal {
            let name = String(cString: signal)
            free(signal)
            exitMessage = "Remote process killed by signal \(name)."
            return 255
        }
        return libssh2_channel_get_exit_status(channel)
    }

    private func teardown() {
        for forward in x11Forwards { forward.close() }
        x11Forwards.removeAll()

        if let session {
            libssh2_session_set_blocking(session, 0)
            _ = libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "Disconnected", "")
            libssh2_session_free(session)
            self.session = nil
        }

        let descriptor = lock.withLock { () -> Int32 in
            defer { socketDescriptor = -1 }
            return socketDescriptor
        }
        if descriptor >= 0 { Darwin.close(descriptor) }
        Darwin.close(wakeRead)
        Darwin.close(wakeWrite)
    }

    // MARK: - Host key

    /// Puts key types already listed in known_hosts first, as ssh does, so a
    /// known server is not shown as new because it offered another key type.
    private func preferKnownHostKeyTypes(_ session: OpaquePointer) {
        let known = SSHKnownHosts.keyTypes(host: options.host, port: options.port)
        guard !known.isEmpty else { return }
        let all = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"]
        func algorithms(for type: String) -> [String] { type == "ssh-rsa" ? ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] : [type] }
        var preferred = known.flatMap(algorithms(for:)).filter(all.contains)
        preferred += all.filter { !preferred.contains($0) }
        _ = libssh2_session_method_pref(session, LIBSSH2_METHOD_HOSTKEY, preferred.joined(separator: ","))
    }

    private func verifyHostKey(_ session: OpaquePointer) -> Bool {
        var length = 0
        var type: Int32 = 0
        guard let key = libssh2_session_hostkey(session, &length, &type) else { return false }
        let keyBase64 = Data(bytes: key, count: length).base64EncodedString()
        let keyType: String
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_RSA: keyType = "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_DSS: keyType = "ssh-dss"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: keyType = "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: keyType = "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: keyType = "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: keyType = "ssh-ed25519"
        default: return false
        }

        let decision = DispatchSemaphore(value: 0)
        let trusted = LockedBox(false)
        DispatchQueue.main.async { [callbacks] in
            MainActor.assumeIsolated {
                callbacks.verifyHostKey(keyType, keyBase64) { value in
                    trusted.value = value
                    decision.signal()
                }
            }
        }
        decision.wait()
        return trusted.value
    }

    // MARK: - Authentication

    /// Returns nil once authenticated, or the message to show.
    private func authenticate(_ session: OpaquePointer) -> String? {
        let user = options.username
        let userLength = UInt32(user.utf8.count)
        guard let list = libssh2_userauth_list(session, user, userLength) else {
            if libssh2_userauth_authenticated(session) != 0 { return nil }
            return "Authentication failed: \(lastError())"
        }
        let methods = String(cString: list).split(separator: ",").map(String.init)
        var errors: [String] = []

        for credential in credentials {
            if closed { return "" }
            switch credential {
            case .agent:
                if methods.contains("publickey"), authenticateWithAgent(session) { return nil }
            case .privateKey(let name, let contents, let passphrase):
                guard methods.contains("publickey") else { continue }
                let result = contents.withUnsafeBytes { pointer in
                    libssh2_userauth_publickey_frommemory(
                        session, user, Int(userLength), nil, 0,
                        pointer.baseAddress!.assumingMemoryBound(to: CChar.self), contents.count,
                        passphrase
                    )
                }
                if result == 0 { return nil }
                if result != LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, result != LIBSSH2_ERROR_AUTHENTICATION_FAILED {
                    errors.append("Cannot use key \(name): \(lastError())")
                }
            case .password(let password):
                if methods.contains("password"),
                   libssh2_userauth_password_ex(session, user, userLength, password, UInt32(password.utf8.count), nil) == 0 {
                    return nil
                }
                if methods.contains("keyboard-interactive") {
                    keyboardInteractivePassword = password
                    defer { keyboardInteractivePassword = nil }
                    if libssh2_userauth_keyboard_interactive_ex(session, user, userLength, keyboardInteractiveCallback) == 0 {
                        return nil
                    }
                }
            }
        }

        let denied = "\(user)@\(options.host): Permission denied (\(methods.joined(separator: ",")))."
        return ([denied] + errors).joined(separator: "\r\n")
    }

    private func authenticateWithAgent(_ session: OpaquePointer) -> Bool {
        guard ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] != nil,
              let agent = libssh2_agent_init(session) else { return false }
        defer {
            _ = libssh2_agent_disconnect(agent)
            libssh2_agent_free(agent)
        }
        guard libssh2_agent_connect(agent) == 0, libssh2_agent_list_identities(agent) == 0 else { return false }

        var previous: UnsafeMutablePointer<libssh2_agent_publickey>?
        var identity: UnsafeMutablePointer<libssh2_agent_publickey>?
        while libssh2_agent_get_identity(agent, &identity, previous) == 0, let current = identity {
            if libssh2_agent_userauth(agent, options.username, current) == 0 { return true }
            previous = current
        }
        return false
    }

    fileprivate func keyboardInteractiveResponses(promptCount: Int, responses: UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?) {
        // Each prompt of a password login asks for the password.
        guard let responses, let password = keyboardInteractivePassword else { return }
        for index in 0..<promptCount {
            responses[index].text = strdup(password)
            responses[index].length = UInt32(password.utf8.count)
        }
    }

    // MARK: - X11

    fileprivate func acceptX11Channel(_ channel: OpaquePointer) {
        guard let x11 = options.x11 else {
            libssh2_channel_free(channel)
            return
        }
        switch x11.connectLocalDisplay() {
        case .success(let socket):
            x11Forwards.append(X11ChannelForward(channel: channel, localSocket: socket, forwarding: x11))
        case .failure(let error):
            deliverText("X11 connection failed: \(error.message)\r\n")
            _ = libssh2_channel_close(channel)
            libssh2_channel_free(channel)
        }
    }

    private func serviceX11() {
        guard !x11Forwards.isEmpty else { return }
        x11Forwards.removeAll { forward in
            if forward.service() { return false }
            forward.close()
            return true
        }
    }

    // MARK: - Helpers

    private func lastError() -> String {
        guard let session else { return "unknown error" }
        var message: UnsafeMutablePointer<CChar>?
        var length: Int32 = 0
        _ = libssh2_session_last_error(session, &message, &length, 0)
        return message.map { String(cString: $0) } ?? "unknown error"
    }

    private func deliver(_ bytes: [UInt8]) {
        guard !closed else { return }
        DispatchQueue.main.async { [callbacks] in
            MainActor.assumeIsolated { callbacks.onData(bytes) }
        }
    }

    private func deliverText(_ text: String) {
        deliver(Array(text.utf8))
    }

    private func report(status: Int32, message: String?) {
        DispatchQueue.main.async { [callbacks] in
            MainActor.assumeIsolated { callbacks.onExit(status, message) }
        }
    }

    private func notifyLocalNetwork(_ event: LocalNetworkEvent) {
        guard let onLocalNetwork = callbacks.onLocalNetwork else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onLocalNetwork(event) }
        }
    }

    struct ConnectError: Error {
        let message: String
        /// The errno of the last connection attempt, or 0.
        var code: Int32 = 0
    }

    private static func connectSocket(host: String, port: Int) -> Result<Int32, ConnectError> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &list)
        guard status == 0, let list else {
            return .failure(ConnectError(message: "ssh: Could not resolve hostname \(host): \(String(cString: gai_strerror(status)))"))
        }
        defer { freeaddrinfo(list) }

        var lastError = ETIMEDOUT
        var entry: UnsafeMutablePointer<addrinfo>? = list
        while let current = entry {
            entry = current.pointee.ai_next
            let descriptor = socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            guard descriptor >= 0 else { continue }

            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(descriptor, SOL_SOCKET, SO_KEEPALIVE, &on, socklen_t(MemoryLayout<Int32>.size))

            // Connect without blocking so an unreachable host times out after 8 seconds.
            let flags = fcntl(descriptor, F_GETFL)
            _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
            var result = Darwin.connect(descriptor, current.pointee.ai_addr, current.pointee.ai_addrlen)
            if result != 0, errno == EINPROGRESS {
                var fds = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                if poll(&fds, 1, 8_000) == 1 {
                    var error: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length)
                    result = error == 0 ? 0 : -1
                    errno = error
                } else {
                    errno = ETIMEDOUT
                }
            }

            if result == 0 {
                _ = fcntl(descriptor, F_SETFL, flags)
                return .success(descriptor)
            }
            lastError = errno
            Darwin.close(descriptor)
        }

        return .failure(ConnectError(message: "ssh: connect to host \(host) port \(port): \(String(cString: strerror(lastError)))", code: lastError))
    }
}

// MARK: - libssh2 callbacks

nonisolated(unsafe) private let keyboardInteractiveCallback: @convention(c) (
    UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, Int32, Int32,
    UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?, UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Void = { _, _, _, _, promptCount, _, responses, abstract in
    guard let pointer = abstract?.pointee else { return }
    let connection = Unmanaged<BuiltinSSHConnection>.fromOpaque(pointer).takeUnretainedValue()
    connection.keyboardInteractiveResponses(promptCount: Int(promptCount), responses: responses)
}

nonisolated(unsafe) private let x11OpenCallback: @convention(c) (
    OpaquePointer?, OpaquePointer?, UnsafeMutablePointer<CChar>?, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Void = { _, channel, _, _, abstract in
    guard let channel, let pointer = abstract?.pointee else { return }
    let connection = Unmanaged<BuiltinSSHConnection>.fromOpaque(pointer).takeUnretainedValue()
    connection.acceptX11Channel(channel)
}

nonisolated enum BuiltinSSHLibrary {
    private static let initialization: Void = { _ = libssh2_init(0) }()

    static func initializeOnce() {
        _ = initialization
    }
}

nonisolated private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
