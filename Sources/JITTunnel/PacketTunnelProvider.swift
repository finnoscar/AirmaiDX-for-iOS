import Foundation
import NetworkExtension
import Darwin

/// A single on-device IPv4 route for the paired debugger. No DNS or default
/// route, forwarding socket, external server, or game traffic.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let queue = DispatchQueue(label: "com.airmai.jit-tunnel.packets")
    private var session = UUID()
    private static let localIP = "10.7.1.1"
    private static let peerIP = "10.7.0.1"
    private static let hostMask = "255.255.255.255"

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            let token = UUID()
            self.session = token
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.peerIP)
            let ipv4 = NEIPv4Settings(addresses: [Self.localIP], subnetMasks: [Self.hostMask])
            ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Self.peerIP, subnetMask: Self.hostMask)]
            ipv4.excludedRoutes = [.default()]
            settings.ipv4Settings = ipv4
            self.setTunnelNetworkSettings(settings) { error in
                self.queue.async {
                    guard self.session == token else { completionHandler(CancellationError()); return }
                    guard error == nil else { completionHandler(error); return }
                    self.read(token)
                    completionHandler(nil)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.session = UUID()
            completionHandler()
        }
    }

    private func read(_ token: UUID) {
        packetFlow.readPackets { [weak self] packets, families in
            guard let self else { return }
            self.queue.async {
                guard self.session == token else { return }
                let replies = zip(packets, families).compactMap { packet, family -> Data? in
                    guard family.int32Value == AF_INET else { return nil }
                    return Self.reflect(packet)
                }
                if !replies.isEmpty {
                    _ = self.packetFlow.writePackets(replies, withProtocols: Array(repeating: NSNumber(value: AF_INET), count: replies.count))
                }
                self.read(token)
            }
        }
    }

    private static func reflect(_ packet: Data) -> Data? {
        // The existing IPv4/TCP checksums remain valid: moving the two equal
        // length address fields leaves both one's-complement sums unchanged.
        var result = packet
        let valid = result.withUnsafeMutableBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= 40, bytes[0] >> 4 == 4, bytes[9] == IPPROTO_TCP else { return false }
            let headerLength = Int(bytes[0] & 0x0f) * 4
            let totalLength = (Int(bytes[2]) << 8) | Int(bytes[3])
            guard headerLength >= 20, totalLength >= headerLength + 20, totalLength == bytes.count,
                  bytes[6] & 0x3f == 0, bytes[7] == 0, // no fragments
                  bytes[12] == 10, bytes[13] == 7, bytes[14] == 1, bytes[15] == 1,
                  bytes[16] == 10, bytes[17] == 7, bytes[18] == 0, bytes[19] == 1 else { return false }
            for byte in 0..<4 { bytes.swapAt(12 + byte, 16 + byte) }
            return true
        }
        return valid ? result : nil
    }
}
