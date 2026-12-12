import Darwin
import Foundation
import Network
import NetworkExtension
import UIKit

struct AirmaiCardProxyReturn: Equatable {
    let requestID: UUID
    let connected: Bool
    let eventID: UUID
}

@MainActor enum AirmaiCardJITProxy {
    static var isInstalled: Bool {
        UIApplication.shared.canOpenURL(URL(string: "airmaicard://jit-proxy/enable")!)
    }

    static func enableURL(requestID: UUID) -> URL? {
        var components = URLComponents()
        components.scheme = "airmaicard"
        components.host = "jit-proxy"
        components.path = "/enable"
        components.queryItems = [URLQueryItem(name: "request", value: requestID.uuidString)]
        return components.url
    }

    static let homeURL = URL(string: "airmaicard://jit-proxy/home")!
}

@MainActor enum JITTunnelConnection {

    enum Connection: String, Sendable {
        case reachable, noTunnel, debugPortUnavailable, remotePairingPortUnavailable
    }

    struct Check: Sendable {
        let connection: Connection
        let remotePairingPort: UInt16?
    }

    static func waitForConnection(afterReturn: Bool) async -> Check {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(afterReturn ? 3_000 : 1_200)
        var port: UInt16?
        repeat {
            var noPortState: Connection = .debugPortUnavailable
            if port == nil {
                let interfaces = await Task.detached(priority: .userInitiated) { localTunnelAddresses() }.value
                if interfaces?.isEmpty == true {
                    noPortState = .noTunnel
                } else if interfaces != nil && !Task.isCancelled {
                    // Resolve the service on every fresh launch before trying
                    // TCP. The default is only for devices that don't advertise.
                    port = await OwnRemotePairingPort.resolve() ?? 49152
                }
            }
            let result: Check
            if let port, !Task.isCancelled {
                let state = await Task.detached(priority: .userInitiated) { debugConnection(port: port) }.value
                result = Check(connection: state, remotePairingPort: state == .reachable ? port : nil)
            } else {
                result = Check(connection: noPortState, remotePairingPort: nil)
            }
            if result.connection == .reachable || clock.now >= deadline || Task.isCancelled { return result }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return result }
        } while true
    }

    /// Check the actual TCP port, without sending debug or pairing data. Keep the
    /// interface check so an ordinary Wi-Fi endpoint or a different VPN can't
    /// validate this connection by accepting the TCP handshake.
    private nonisolated static func debugConnection(port: UInt16) -> Connection {
        guard let tunnelAddresses = localTunnelAddresses() else { return .debugPortUnavailable }
        guard !tunnelAddresses.isEmpty else { return .noTunnel }
        // StikJIT connects to the iOS Remote Pairing service. A response from
        // lockdownd alone proves the tunnel is carrying traffic, not JIT readiness.
        if canConnect(port: port, tunnelAddresses: tunnelAddresses) { return .reachable }
        return canConnect(port: 62078, tunnelAddresses: tunnelAddresses) ? .remotePairingPortUnavailable : .debugPortUnavailable
    }

    private nonisolated static func canConnect(port: UInt16, tunnelAddresses: Set<in_addr_t>) -> Bool {
        var peer = sockaddr_in()
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_port = port.bigEndian
        guard inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) == 1 else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let connected = withUnsafePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                Darwin.connect(fd, address, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { return false }
            var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&event, 1, 350) > 0 else { return false }
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                return false
            }
        }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        return bound == 0 && tunnelAddresses.contains(local.sin_addr.s_addr)
    }

    private nonisolated static func localTunnelAddresses() -> Set<in_addr_t>? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var addresses = Set<in_addr_t>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard String(cString: entry.pointee.ifa_name).hasPrefix("utun"),
                  (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if UInt32(bigEndian: ip) & 0xFFFF0000 == 0x0A070000 { addresses.insert(ip) }
        }
        return addresses
    }
}

/// Resolve only our device's loopback advertisement. Nearby devices advertise
/// the same service on Wi-Fi; their ports must not be used for local JIT.
private final class OwnRemotePairingPort: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airmai.local-jit.port-discovery")
    private var completion: CheckedContinuation<UInt16?, Never>?
    private var browser: NWBrowser?
    private var connection: NWConnection?

    static func resolve() async -> UInt16? {
        await withCheckedContinuation { continuation in
            let lookup = OwnRemotePairingPort()
            lookup.queue.async { lookup.start(continuation) }
            lookup.queue.asyncAfter(deadline: .now() + .milliseconds(1600)) { lookup.finish(nil) }
        }
    }

    private func start(_ continuation: CheckedContinuation<UInt16?, Never>) {
        completion = continuation
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.connection == nil, self.completion != nil else { return }
            for result in results {
                guard case .service(let name, let type, let domain, _) = result.endpoint,
                      let own = result.interfaces.first(where: { $0.type == .loopback }) else { continue }
                let parameters = NWParameters.tcp
                parameters.requiredInterface = own
                let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: own)
                let connection = NWConnection(to: endpoint, using: parameters)
                self.connection = connection
                connection.pathUpdateHandler = { [weak self, weak connection] _ in self?.readPort(from: connection) }
                connection.stateUpdateHandler = { [weak self, weak connection] _ in self?.readPort(from: connection) }
                connection.start(queue: self.queue)
                break
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish(nil) }
        }
        browser.start(queue: queue)
    }

    private func readPort(from connection: NWConnection?) {
        guard case .hostPort(_, let port) = connection?.currentPath?.remoteEndpoint, port.rawValue != 0 else { return }
        finish(port.rawValue)
    }

    private func finish(_ port: UInt16?) {
        guard let completion else { return }
        self.completion = nil
        browser?.cancel()
        connection?.cancel()
        browser = nil
        connection = nil
        completion.resume(returning: port)
    }
}

@MainActor enum JITLocalTunnel {
    private static var providerIdentifier: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("AirmaiJITTunnel.appex") else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    static var isBundled: Bool { providerIdentifier != nil }

    /// A connection started by this launch. An already connected profile
    /// belongs to the user and is left connected.
    struct Lease {
        fileprivate let manager: NETunnelProviderManager
        @MainActor func end() { manager.connection.stopVPNTunnel() }
    }

    static func connect() async throws -> Lease? {
        guard let providerIdentifier else { return nil }
        let profiles = try await NETunnelProviderManager.loadAllFromPreferences()
        let existing = profiles.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerIdentifier
        }
        let manager = existing ?? NETunnelProviderManager()
        if existing == nil {
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerIdentifier
            configuration.serverAddress = "10.7.0.1"
            configuration.includeAllNetworks = false
            manager.protocolConfiguration = configuration
            manager.localizedDescription = String(localized: "AirmaiDX 本机调试连接")
        }
        if existing == nil || !manager.isEnabled {
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }

        let clock = ContinuousClock()
        let connection = manager.connection
        let ending = clock.now + .seconds(5)
        while connection.status == .disconnecting && clock.now < ending {
            try await Task.sleep(for: .milliseconds(150))
        }
        if connection.status == .connected { return nil }
        let startedHere = connection.status != .connecting && connection.status != .reasserting
        if startedHere { try connection.startVPNTunnel() }
        do {
            let deadline = clock.now + .seconds(15)
            while clock.now < deadline {
                if connection.status == .connected { return startedHere ? Lease(manager: manager) : nil }
                try await Task.sleep(for: .milliseconds(150))
            }
            throw NSError(domain: "AirmaiDX.JITLocalTunnel", code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "本机调试连接超时。请检查 VPN 是否已获系统授权，以及是否有其他 VPN 正在使用。")])
        } catch {
            if startedHere { connection.stopVPNTunnel() }
            throw error
        }
    }
}
