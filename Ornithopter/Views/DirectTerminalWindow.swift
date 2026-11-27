//
//  DirectTerminalWindow.swift
//  Ornithopter
//
//  A single-terminal window for connections the app makes itself (serial
//  devices and Telnet/raw TCP): no tabs, splits or file explorer. Kept
//  separate from the SSH window code.
//

import AppKit
import Combine
import SwiftUI

#if canImport(SwiftTerm)
import SwiftTerm
#endif

/// What the session needs from a serial port or network connection.
nonisolated protocol DirectConnection: AnyObject, Sendable {
    func write(_ bytes: [UInt8])
    func sendBreak()
    func resize(columns: Int, rows: Int)
    func close()
}

enum DirectTerminalWindowManager {
    private static var windowsByProfile: [ServerProfile.ID: NSWindow] = [:]
    private static var closeObservers: [ServerProfile.ID: NSObjectProtocol] = [:]

    /// One window per profile (a serial device can only be opened once).
    static func open(profile: ServerProfile) {
        if let window = windowsByProfile[profile.id] {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let session = DirectTerminalSession(profile: profile)
        let controller = NSHostingController(rootView: DirectTerminalView(session: session))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.title = profile.displayName
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 820, height: 520))
        window.contentMinSize = NSSize(width: 480, height: 260)
        window.center()
        windowsByProfile[profile.id] = window

        closeObservers[profile.id] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                session.disconnect()
                windowsByProfile[profile.id] = nil
                if let observer = closeObservers.removeValue(forKey: profile.id) {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }

        window.makeKeyAndOrderFront(nil)
        session.connect()
    }
}

@MainActor
final class DirectTerminalSession: ObservableObject {
    enum State: Equatable {
        case connecting
        case connected
        case disconnected(String?)
    }

    @Published private(set) var state = State.disconnected(nil)
    let profile: ServerProfile
    private var connection: DirectConnection?
    private var generation = 0
    private var serverEchoes = false
    private var columns = 80
    private var rows = 24
    /// Output that arrives before the terminal view exists.
    private var pendingOutput: [UInt8] = []

#if canImport(SwiftTerm)
    weak var terminalView: TerminalView? {
        didSet {
            guard let terminalView, !pendingOutput.isEmpty else { return }
            terminalView.feed(byteArray: pendingOutput[...])
            pendingOutput.removeAll()
        }
    }
#endif

    init(profile: ServerProfile) {
        self.profile = profile
    }

    var isConnected: Bool { state == .connected }

    /// Device name or host:port for the header.
    var title: String {
        switch profile.kind {
        case .serial:
            return profile.serial.deviceName.isEmpty ? profile.displayName : profile.serial.deviceName
        case .telnet:
            return profile.telnet.address
        case .ssh:
            return profile.displayName
        }
    }

    /// "115200 8N1", "Telnet" or "Raw TCP".
    var detail: String {
        switch profile.kind {
        case .serial: return profile.serial.summary
        case .telnet: return profile.telnet.mode == .telnet ? "Telnet" : "Raw TCP"
        case .ssh: return "SSH"
        }
    }

    var supportsBreak: Bool {
        switch profile.kind {
        case .serial: return true
        case .telnet: return profile.telnet.mode == .telnet
        case .ssh: return false
        }
    }

    /// Serial and raw TCP follow the setting; Telnet echoes locally unless
    /// the server agreed to echo.
    private var echoesLocally: Bool {
        switch profile.kind {
        case .serial: return profile.serial.localEcho
        case .telnet: return profile.telnet.mode == .raw ? profile.telnet.localEcho : !serverEchoes
        case .ssh: return false
        }
    }

    func connect() {
        closeConnection()
        let generation = generation
        state = .connecting
        serverEchoes = false

        let onData: @Sendable ([UInt8]) -> Void = { [weak self] bytes in
            DispatchQueue.main.async { self?.received(bytes, generation: generation) }
        }
        let onClose: @Sendable (Error?) -> Void = { [weak self] error in
            DispatchQueue.main.async { self?.connectionClosed(error, generation: generation) }
        }

        switch profile.kind {
        case .serial:
            do {
                connection = try SerialPort.open(path: profile.serial.devicePath, settings: profile.serial, onData: onData, onClose: onClose)
                state = .connected
            } catch {
                connection = nil
                state = .disconnected(error.localizedDescription)
            }
        case .telnet:
            connection = TelnetConnection.open(
                settings: profile.telnet,
                columns: columns,
                rows: rows,
                callbacks: .init(
                    onReady: { [weak self] in
                        DispatchQueue.main.async { self?.connectionReady(generation: generation) }
                    },
                    onData: onData,
                    onClose: onClose,
                    onServerEchoChange: { [weak self] echoes in
                        DispatchQueue.main.async {
                            guard let self, generation == self.generation else { return }
                            self.serverEchoes = echoes
                        }
                    }
                )
            )
        case .ssh:
            state = .disconnected(nil)
        }
    }

    func disconnect() {
        closeConnection()
        state = .disconnected(nil)
    }

    func sendBreak() {
        connection?.sendBreak()
    }

    func clearScreen() {
        // Clear screen, clear scrollback, cursor home.
        output(Array("\u{1b}[2J\u{1b}[3J\u{1b}[H".utf8))
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0, columns != self.columns || rows != self.rows else { return }
        self.columns = columns
        self.rows = rows
        connection?.resize(columns: columns, rows: rows)
    }

    func send(_ data: ArraySlice<UInt8>) {
        guard let connection, isConnected else {
            NSSound.beep()
            return
        }

        switch profile.kind {
        case .serial: connection.write(profile.serial.translatingReturn(data))
        case .telnet: connection.write(profile.telnet.translatingReturn(data))
        case .ssh: return
        }

        if echoesLocally {
            output(Self.echo(for: data))
        }
    }

    /// What local echo shows for typed bytes: Return moves to a new line and
    /// Delete erases the previous character.
    nonisolated static func echo(for data: ArraySlice<UInt8>) -> [UInt8] {
        var result: [UInt8] = []
        for byte in data {
            switch byte {
            case 0x0d: result.append(contentsOf: [0x0d, 0x0a])
            case 0x7f, 0x08: result.append(contentsOf: [0x08, 0x20, 0x08])
            default: result.append(byte)
            }
        }
        return result
    }

    /// Invalidates callbacks from the previous connection.
    private func closeConnection() {
        generation += 1
        connection?.close()
        connection = nil
    }

    private func connectionReady(generation: Int) {
        guard generation == self.generation else { return }
        state = .connected
    }

    private func received(_ bytes: [UInt8], generation: Int) {
        guard generation == self.generation else { return }
        output(bytes)
    }

    private func connectionClosed(_ error: Error?, generation: Int) {
        guard generation == self.generation else { return }
        connection = nil
        state = .disconnected(error?.localizedDescription)
        if (error as? TelnetConnection.ConnectionError)?.localNetworkDenied == true {
            let host = profile.telnet.trimmedHost
            DispatchQueue.main.async { LocalNetworkAccess.showDeniedAlert(host: host) }
        }
    }

    private func output(_ bytes: [UInt8]) {
#if canImport(SwiftTerm)
        if let terminalView {
            terminalView.feed(byteArray: bytes[...])
            return
        }
#endif
        pendingOutput.append(contentsOf: bytes)
    }
}

struct DirectTerminalView: View {
    @ObservedObject var session: DirectTerminalSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                Text(verbatim: session.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                Text(verbatim: session.detail)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(statusIsError ? SwiftUI.Color(nsColor: .systemRed) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                if session.supportsBreak {
                    Button("Send Break") { session.sendBreak() }
                        .disabled(!session.isConnected)
                        .help("Send a break signal")
                }

                Button("Clear") { session.clearScreen() }

                if session.isConnected {
                    Button("Disconnect") { session.disconnect() }
                } else {
                    Button("Connect") { session.connect() }
                        .keyboardShortcut("r", modifiers: .command)
                        .disabled(session.state == .connecting)
                }
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(SwiftUI.Color(nsColor: .controlBackgroundColor))

            Divider()

            DirectTerminalRepresentable(session: session)
        }
        .frame(minWidth: 480, minHeight: 260)
    }

    private var statusColor: SwiftUI.Color {
        switch session.state {
        case .connected: return SwiftUI.Color(nsColor: .systemGreen)
        case .connecting: return SwiftUI.Color(nsColor: .systemYellow)
        case .disconnected: return SwiftUI.Color(nsColor: .tertiaryLabelColor)
        }
    }

    private var statusIsError: Bool {
        if case .disconnected(let message?) = session.state { return !message.isEmpty }
        return false
    }

    private var statusText: LocalizedStringKey {
        switch session.state {
        case .connected: return "Connected"
        case .connecting: return "Connecting..."
        case .disconnected(let message?): return "\(message)"
        case .disconnected(nil): return "Disconnected"
        }
    }
}

#if canImport(SwiftTerm)

private struct DirectTerminalRepresentable: NSViewRepresentable {
    let session: DirectTerminalSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeNSView(context: Context) -> TerminalView {
        // Same look as the SSH terminal.
        let view = TerminalView(frame: .zero)
        view.nativeBackgroundColor = NSColor(calibratedWhite: 0.03, alpha: 1)
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.88, alpha: 1)
        view.caretColor = NSColor(calibratedRed: 0.65, green: 0.95, blue: 0.62, alpha: 1)
        view.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.changeScrollback(20_000)
        view.terminalDelegate = context.coordinator
        session.terminalView = view
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        context.coordinator.session = session
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        var session: DirectTerminalSession

        init(session: DirectTerminalSession) {
            self.session = session
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            session.send(data)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            session.resize(columns: newCols, rows: newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

#else

private struct DirectTerminalRepresentable: View {
    let session: DirectTerminalSession

    var body: some View {
        ContentUnavailableView("SwiftTerm Not Linked", systemImage: "terminal")
    }
}

#endif
