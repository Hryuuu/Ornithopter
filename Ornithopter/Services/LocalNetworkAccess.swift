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
        // A connection to a host name reports a satisfied path even when
        // every address behind it is blocked, so probe each address.
        let addresses = numericAddresses(host: host, port: port)
        guard !addresses.isEmpty, let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return .unreachable
        }
        let state = ProbeState(count: addresses.count)
        let queue = DispatchQueue(label: "Ornithopter local network check")
        let probes = addresses.enumerated().map { index, address in
            let probe = NWConnection(host: NWEndpoint.Host(address), port: endpointPort, using: .tcp)
            probe.stateUpdateHandler = { [weak probe] update in
                switch update {
                case .ready:
                    state.set(index, .reachable)
                case .waiting:
                    state.set(index, isDenied(probe?.currentPath) ? .denied : .unreachable)
                case .failed:
                    state.set(index, .unreachable)
                default:
                    break
                }
            }
            probe.start(queue: queue)
            return probe
        }
        defer {
            for probe in probes {
                probe.stateUpdateHandler = nil
                probe.cancel()
            }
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

    private static func numericAddresses(host: String, port: Int) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let list else { return [] }
        defer { freeaddrinfo(list) }

        var addresses: [String] = []
        var entry: UnsafeMutablePointer<addrinfo>? = list
        while let current = entry {
            entry = current.pointee.ai_next
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let address = String(cString: name)
            if !addresses.contains(address) { addresses.append(address) }
        }
        return addresses
    }

    /// Whether a connection's path is blocked because Local Network access is off.
    private static func isDenied(_ path: NWPath?) -> Bool {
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
        private var results: [Outcome?]

        init(count: Int) {
            results = Array(repeating: nil, count: count)
        }

        /// The outcome once it is known, and whether any address is blocked.
        var snapshot: (Outcome?, Bool) {
            lock.withLock {
                let denied = results.contains { $0 == .denied }
                if results.contains(where: { $0 == .reachable }) { return (.reachable, denied) }
                if results.allSatisfy({ $0 == .unreachable }) { return (.unreachable, false) }
                return (nil, denied)
            }
        }

        func set(_ index: Int, _ outcome: Outcome) {
            lock.withLock { results[index] = outcome }
        }
    }
}
