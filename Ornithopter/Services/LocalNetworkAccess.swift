//
//  LocalNetworkAccess.swift
//  Ornithopter
//

import AppKit
import Foundation
import Network

/// macOS asks before an app reaches devices on the local network. Until the
/// user allows it, connections there fail with "No route to host".
nonisolated enum LocalNetworkAccess {
    enum Outcome {
        /// The host can be reached now, for example after the user allowed access.
        case reachable
        /// Local Network access stayed off.
        case denied
        /// Unreachable for another reason.
        case unreachable
    }

    /// Asks Network.framework whether Local Network privacy blocks host:port,
    /// waiting up to `timeout` for the user to answer the permission prompt.
    /// `onWaiting` runs once when access is found to be off. Blocks the
    /// calling thread; do not call it on the main thread.
    static func waitForAccess(
        host: String,
        port: Int,
        timeout: TimeInterval,
        isCancelled: () -> Bool,
        onWaiting: () -> Void
    ) -> Outcome {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .unreachable }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        let state = ProbeState()
        connection.stateUpdateHandler = { [weak connection] update in
            switch update {
            case .ready:
                state.finish(.reachable)
            case .waiting:
                if isDenied(connection?.currentPath) {
                    state.markDenied()
                } else {
                    state.finish(.unreachable)
                }
            case .failed:
                state.finish(.unreachable)
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "Ornithopter local network check"))
        defer {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }

        let deadline = Date().addingTimeInterval(timeout)
        var reportedWaiting = false
        while Date() < deadline, !isCancelled() {
            let (outcome, denied) = state.snapshot
            if let outcome { return outcome }
            if denied, !reportedWaiting {
                reportedWaiting = true
                onWaiting()
            }
            usleep(100_000)
        }
        let (outcome, denied) = state.snapshot
        return outcome ?? (denied ? .denied : .unreachable)
    }

    /// Whether a connection's path is blocked because Local Network access is off.
    static func isDenied(_ path: NWPath?) -> Bool {
        path?.unsatisfiedReason == .localNetworkDenied
    }

    @MainActor
    static func showDeniedAlert(host: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Local Network Access Is Off", comment: "Local Network privacy alert title")
        alert.informativeText = String(
            format: NSLocalizedString("Ornithopter can't reach %@ because Local Network access is turned off. Turn it on for Ornithopter in System Settings, then connect again.", comment: "Local Network privacy alert message"),
            host
        )
        alert.addButton(withTitle: NSLocalizedString("Open System Settings", comment: "Button that opens System Settings"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    private final class ProbeState: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Outcome?
        private var denied = false

        var snapshot: (Outcome?, Bool) { lock.withLock { (outcome, denied) } }

        func finish(_ value: Outcome) {
            lock.withLock { if outcome == nil { outcome = value } }
        }

        func markDenied() {
            lock.withLock { denied = true }
        }
    }
}
