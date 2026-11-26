//
//  BuiltinSSHConnection.swift
//  Ornithopter
//

import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH

/// One interactive SSH session over SwiftNIO SSH: a pty plus a shell or a
/// command, with bytes passed to and from the terminal view.
/// Callbacks run on the main queue.
nonisolated final class BuiltinSSHConnection: @unchecked Sendable {
    struct Options {
        var host: String
        var port: Int
        var username: String
        var command: String?
        var terminalType = "xterm-256color"
        var columns: Int
        var rows: Int
    }

    struct Callbacks {
        /// Decides whether to trust the server's key; call the completion with the decision.
        var verifyHostKey: @MainActor (_ key: NIOSSHPublicKey, _ completion: @escaping (Bool) -> Void) -> Void
        var onData: @MainActor ([UInt8]) -> Void
        /// The remote exit status, or 255 with a message when the connection failed.
        var onExit: @MainActor (_ status: Int32, _ message: String?) -> Void
    }

    private let options: Options
    private let offers: [NIOSSHUserAuthenticationOffer.Offer]
    private let callbacks: Callbacks
    private let lock = NSLock()
    private var connection: Channel?
    private var session: Channel?
    private var failure: String?
    private var exitStatus: Int32?
    private var didFinish = false
    private var isClosed = false

    init(options: Options, offers: [NIOSSHUserAuthenticationOffer.Offer], callbacks: Callbacks) {
        self.options = options
        self.offers = offers
        self.callbacks = callbacks
    }

    func start() {
        BuiltinSSHAlgorithms.registerOnce()

        let userAuth = UserAuthDelegate(username: options.username, offers: offers) { [weak self] methods in
            self?.recordFailure("\(self?.options.username ?? "")@\(self?.options.host ?? ""): Permission denied (\(methods)).")
        }
        let hostAuth = HostKeyDelegate(verify: callbacks.verifyHostKey) { [weak self] reason in
            self?.recordFailure(reason)
        }

        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(8))
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_NODELAY), value: 1)
            .channelInitializer { [weak self] channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: hostAuth)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(ConnectionErrorHandler { error in
                        self?.recordFailure(Self.describe(error))
                    })
                }
            }

        bootstrap.connect(host: options.host, port: options.port).flatMap { [weak self] channel -> EventLoopFuture<Channel> in
            guard let self else { return channel.close().flatMap { channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) } }
            self.lock.withLock { self.connection = channel }
            if self.lock.withLock({ self.isClosed }) { channel.close(promise: nil) }

            channel.closeFuture.whenComplete { _ in self.finish() }
            return channel.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
                let promise = channel.eventLoop.makePromise(of: Channel.self)
                ssh.createChannel(promise, channelType: .session) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(SessionHandler(connection: self))
                    }
                }
                return promise.futureResult
            }
        }.whenComplete { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let child):
                self.lock.withLock { self.session = child }
                if self.lock.withLock({ self.isClosed }) { child.close(promise: nil) }
                child.closeFuture.whenComplete { _ in
                    self.lock.withLock { self.connection }?.close(promise: nil)
                }
            case .failure(let error):
                self.recordFailure(Self.describe(error))
                self.lock.withLock { self.connection }?.close(promise: nil)
                self.finish()
            }
        }
    }

    func write(_ bytes: ArraySlice<UInt8>) {
        guard let session = lock.withLock({ self.session }) else { return }
        var buffer = session.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        session.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0, let session = lock.withLock({ self.session }) else { return }
        let request = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: columns,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        session.triggerUserOutboundEvent(request, promise: nil)
    }

    /// Closes the session without reporting an exit.
    func close() {
        let (session, connection) = lock.withLock { () -> (Channel?, Channel?) in
            isClosed = true
            didFinish = true
            return (self.session, self.connection)
        }
        session?.close(promise: nil)
        connection?.close(promise: nil)
    }

    // MARK: - Session events

    fileprivate var sessionOptions: Options { options }

    fileprivate func received(_ bytes: [UInt8]) {
        guard !lock.withLock({ isClosed }) else { return }
        DispatchQueue.main.async { [callbacks] in
            MainActor.assumeIsolated { callbacks.onData(bytes) }
        }
    }

    fileprivate func recordExit(_ status: Int32) {
        lock.withLock { exitStatus = status }
    }

    fileprivate func recordFailure(_ message: String) {
        lock.withLock {
            if failure == nil { failure = message }
        }
    }

    private func finish() {
        let result = lock.withLock { () -> (Int32, String?)? in
            guard !didFinish else { return nil }
            didFinish = true
            if let exitStatus { return (exitStatus, nil) }
            return (255, failure ?? "Connection to \(options.host) closed.")
        }
        guard let (status, message) = result else { return }
        DispatchQueue.main.async { [callbacks] in
            MainActor.assumeIsolated { callbacks.onExit(status, message) }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? NIOConnectionError {
            if error.dnsAAAAError != nil || error.dnsAError != nil, error.connectionErrors.isEmpty {
                return "Could not resolve hostname \(error.host): nodename nor servname provided, or not known"
            }
            if let first = error.connectionErrors.first {
                return "connect to host \(error.host) port \(error.port): \(describe(first.error))"
            }
        }
        if let error = error as? IOError {
            return String(cString: strerror(error.errnoCode))
        }
        if error is ChannelError, case .connectTimeout = error as? ChannelError {
            return "Connection timed out"
        }
        if let error = error as? LocalizedError, let description = error.errorDescription {
            return description
        }
        return String(describing: error)
    }
}

// MARK: - Handlers

nonisolated private final class SessionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let connection: BuiltinSSHConnection

    init(connection: BuiltinSSHConnection) {
        self.connection = connection
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // Lets the shell's output drain after the server closes its input side.
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
    }

    func channelActive(context: ChannelHandlerContext) {
        let options = connection.sessionOptions
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false,
            term: options.terminalType,
            terminalCharacterWidth: options.columns,
            terminalRowHeight: options.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        context.triggerUserOutboundEvent(pty, promise: nil)

        if let command = options.command {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true), promise: nil)
        } else {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = data.data else { return }
        connection.received(Array(buffer.readableBytesView))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            connection.recordExit(Int32(truncatingIfNeeded: status.exitStatus))
        case let signal as SSHChannelRequestEvent.ExitSignal:
            connection.recordFailure("Remote process killed by signal \(signal.signalName).")
            connection.recordExit(255)
        case is ChannelFailureEvent:
            connection.recordFailure("The server refused to start a session.")
            context.close(promise: nil)
        case let event as ChannelEvent where event == .inputClosed:
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        connection.recordFailure(String(describing: error))
        context.close(promise: nil)
    }
}

nonisolated private final class ConnectionErrorHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private let onError: (Error) -> Void

    init(onError: @escaping (Error) -> Void) {
        self.onError = onError
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onError(error)
        context.close(promise: nil)
    }
}

nonisolated private final class UserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private var offers: [NIOSSHUserAuthenticationOffer.Offer]
    private let onExhausted: (String) -> Void

    init(username: String, offers: [NIOSSHUserAuthenticationOffer.Offer], onExhausted: @escaping (String) -> Void) {
        self.username = username
        self.offers = offers
        self.onExhausted = onExhausted
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        while !offers.isEmpty {
            let offer = offers.removeFirst()
            let allowed: Bool
            switch offer {
            case .password: allowed = availableMethods.contains(.password)
            case .privateKey: allowed = availableMethods.contains(.publicKey)
            default: allowed = true
            }

            if allowed {
                nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: offer))
                return
            }
        }

        var names: [String] = []
        if availableMethods.contains(.publicKey) { names.append("publickey") }
        if availableMethods.contains(.password) { names.append("password") }
        if availableMethods.contains(.hostBased) { names.append("hostbased") }
        onExhausted(names.isEmpty ? "keyboard-interactive" : names.joined(separator: ","))
        // Failing, not succeeding with nil, makes SwiftNIO SSH close the connection.
        nextChallengePromise.fail(AuthenticationExhausted())
    }

    private struct AuthenticationExhausted: Error {}
}

nonisolated private final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let verify: @MainActor (NIOSSHPublicKey, @escaping (Bool) -> Void) -> Void
    private let onRejected: (String) -> Void

    init(verify: @escaping @MainActor (NIOSSHPublicKey, @escaping (Bool) -> Void) -> Void, onRejected: @escaping (String) -> Void) {
        self.verify = verify
        self.onRejected = onRejected
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let verify = verify
        let onRejected = onRejected
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                verify(hostKey) { trusted in
                    if trusted {
                        validationCompletePromise.succeed(())
                    } else {
                        onRejected("Host key verification failed.")
                        validationCompletePromise.fail(HostKeyRejected())
                    }
                }
            }
        }
    }

    private struct HostKeyRejected: Error {}
}
