//
//  SerialTerminalWindow.swift
//  Ornithopter
//
//  A single-terminal window for a serial device: no tabs, splits or file
//  explorer. Kept separate from the SSH window code.
//

import AppKit
import Combine
import SwiftUI

#if canImport(SwiftTerm)
import SwiftTerm
#endif

enum SerialSessionWindowManager {
    private static var windowsByProfile: [ServerProfile.ID: NSWindow] = [:]
    private static var closeObservers: [ServerProfile.ID: NSObjectProtocol] = [:]

    /// One window per device profile: the device can only be opened once.
    static func open(profile: ServerProfile) {
        if let window = windowsByProfile[profile.id] {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let session = SerialSession(profile: profile)
        let controller = NSHostingController(rootView: SerialConnectionView(session: session))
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
final class SerialSession: ObservableObject {
    enum State: Equatable {
        case connecting
        case connected
        case disconnected(String?)
    }

    @Published private(set) var state = State.disconnected(nil)
    let profile: ServerProfile
    private var port: SerialPort?
    private var generation = 0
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

    func connect() {
        closePort()
        generation += 1
        let generation = generation
        state = .connecting

        do {
            port = try SerialPort.open(
                path: profile.serial.devicePath,
                settings: profile.serial,
                onData: { [weak self] bytes in
                    DispatchQueue.main.async { self?.received(bytes, generation: generation) }
                },
                onClose: { [weak self] error in
                    DispatchQueue.main.async { self?.portClosed(error, generation: generation) }
                }
            )
            state = .connected
        } catch {
            port = nil
            state = .disconnected(error.localizedDescription)
        }
    }

    func disconnect() {
        closePort()
        state = .disconnected(nil)
    }

    func sendBreak() {
        port?.sendBreak()
    }

    func clearScreen() {
        // Clear screen, clear scrollback, cursor home.
        output(Array("\u{1b}[2J\u{1b}[3J\u{1b}[H".utf8))
    }

    func send(_ data: ArraySlice<UInt8>) {
        guard let port, isConnected else {
            NSSound.beep()
            return
        }

        port.write(profile.serial.translatingReturn(data))
        if profile.serial.localEcho {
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

    private func closePort() {
        generation += 1
        port?.close()
        port = nil
    }

    private func received(_ bytes: [UInt8], generation: Int) {
        guard generation == self.generation else { return }
        output(bytes)
    }

    private func portClosed(_ error: Error?, generation: Int) {
        guard generation == self.generation else { return }
        port = nil
        state = .disconnected(error?.localizedDescription)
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

struct SerialConnectionView: View {
    @ObservedObject var session: SerialSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                Text(verbatim: session.profile.serial.deviceName.isEmpty ? session.profile.displayName : session.profile.serial.deviceName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                Text(verbatim: session.profile.serial.summary)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(statusIsError ? SwiftUI.Color(nsColor: .systemRed) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                Button("Send Break") { session.sendBreak() }
                    .disabled(!session.isConnected)
                    .help("Send a serial break signal")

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

            SerialTerminalRepresentable(session: session)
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

private struct SerialTerminalRepresentable: NSViewRepresentable {
    let session: SerialSession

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
        var session: SerialSession

        init(session: SerialSession) {
            self.session = session
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            session.send(data)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

#else

private struct SerialTerminalRepresentable: View {
    let session: SerialSession

    var body: some View {
        ContentUnavailableView("SwiftTerm Not Linked", systemImage: "terminal")
    }
}

#endif
