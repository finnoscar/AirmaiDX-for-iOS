import Foundation

struct LocalJITRequest: Codable {
    static let requestKey = "airmai-jit-request"
    static let responseKey = "airmai-jit-response"
    let pid: Int32
    let pairing: Data
    let script: String
    struct Response: Codable {
        let success: Bool
        let message: String
    }
}
