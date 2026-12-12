import Foundation

struct LocalJITRequest: Codable {
    static let requestKey = "airmai-jit-request"
    static let responseKey = "airmai-jit-response"
    let pid: Int32
    let pairing: Data
    let script: String
    var remotePairingPort: UInt16?

    struct Response: Codable {
        let success: Bool
        let message: String
        var failure: Failure?
        var canRetryConnection: Bool?
        var stage: Stage?
    }

    enum Stage: String, Codable, Sendable {
        case helper, checkingReachability, checkingDDI, downloadingDDI, mountingDDI, verifyingDDI, connectingDebugger
        case creatingRSDTunnel, queryingInstalledDDI, connectingRemoteServer, connectingDebugProxy
    }

    enum Failure: String, Codable {
        case connection, pairing, developerImage, debugger, helper
    }
}
