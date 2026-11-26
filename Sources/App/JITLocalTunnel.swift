import Darwin
import Foundation
import NetworkExtension
import UIKit

@MainActor enum ExternalJITVPN {
    static let storeURL = URL(string: "https://apps.apple.com/app/id6755608044")!
    // LocalDevVPN's documented URL handler initiates the connection in its own app.
    static let connectURL = URL(string: "localdevvpn://enable")!

    static var isInstalled: Bool {
        UIApplication.shared.canOpenURL(connectURL)
    }

    /// Route lookup only. UDP connect selects the local interface without sending a packet.
    static var hasDebugRoute: Bool {
        var peer = sockaddr_in()
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_port = UInt16(62078).bigEndian
        guard inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) == 1 else { return false }
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return false }
        defer { Darwin.close(socket) }
        let result = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { return false }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socket, $0, &length)
            }
        }
        guard bound == 0, UInt32(bigEndian: local.sin_addr.s_addr) & 0xFFFF0000 == 0x0A070000 else { return false }

        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return false }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard String(cString: entry.pointee.ifa_name).hasPrefix("utun"),
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            if address.withMemoryRebound(to: sockaddr_in.self, capacity: 1, {
                $0.pointee.sin_addr.s_addr == local.sin_addr.s_addr
            }) { return true }
        }
        return false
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
