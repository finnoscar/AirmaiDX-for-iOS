import Foundation
import CryptoKit

/// Same-device, one-shot NFC handoff. No LAN listener or saved pairing is used.
/// Custom schemes do not authenticate app identity. The initiating app retains
/// its private key in memory; card identifiers never appear in plaintext URLs.
public enum CardAppHandoff {
    public static let lifetime: TimeInterval = 120
    public enum Failure: Error { case invalidURL, expired, invalidResult, wrongPage, consumed }

    public struct Request: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let expires: Int64
        public let publicKey: Data

        fileprivate init(key: Curve25519.KeyAgreement.PublicKey, now: Date) {
            id = UUID()
            expires = Int64(now.timeIntervalSince1970 + lifetime)
            publicKey = key.rawRepresentation
        }

        public init(url: URL, now: Date = Date()) throws {
            let query = try CardAppHandoff.query(url, schemes: ["airmaicard-scan-v1", "airmaicard", "airmai-card"], host: "scan",
                                               keys: ["v", "id", "expires", "key"])
            guard query["v"] == "1", let id = UUID(uuidString: query["id"] ?? ""),
                  let expires = Int64(query["expires"] ?? ""),
                  let key = decode(query["key"] ?? ""), key.count == 32,
                  (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: key)) != nil else { throw Failure.invalidURL }
            self.id = id; self.expires = expires; publicKey = key
            try validate(now: now)
        }

        public func validate(now: Date = Date()) throws {
            let remaining = Double(expires) - now.timeIntervalSince1970
            guard remaining > 0, remaining <= lifetime + 1 else { throw Failure.expired }
        }

        public func url(scheme: String = "airmaicard-scan-v1") -> URL {
            // The caller chooses only a known, installed legacy/current scheme.
            makeURL(scheme: ["airmai-card", "airmaicard"].contains(scheme) ? scheme : "airmaicard-scan-v1", host: "scan", items: [
                "v": "1", "id": id.uuidString, "expires": String(expires), "key": encode(publicKey)
            ])
        }

        fileprivate var context: Data { Data("airmai-card/1/\(id.uuidString)/\(expires)".utf8) }

        public func callback(for result: Result, now: Date = Date()) throws -> URL {
            try validate(now: now)
            try result.validate()
            let key = Curve25519.KeyAgreement.PrivateKey()
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
            let secret = try key.sharedSecretFromKeyAgreement(with: peer)
            let symmetric = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: context,
                                                           sharedInfo: Data("scan-result".utf8), outputByteCount: 32)
            let sealed = try AES.GCM.seal(JSONEncoder().encode(result), using: symmetric, authenticating: context)
            guard let box = sealed.combined else { throw Failure.invalidResult }
            // A fixed callback prevents incoming requests from forwarding cards
            // to arbitrary schemes or Internet hosts.
            return makeURL(scheme: "airmaidx", host: "card-return", items: [
                "v": "1", "id": id.uuidString, "key": encode(key.publicKey.rawRepresentation), "box": encode(box)
            ])
        }
    }

    public struct Result: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable { case scanned, cancelled, unavailable }
        public let status: Status
        public let idm: Data?
        public let accessCode: String?

        public init(status: Status, idm: Data? = nil, accessCode: String? = nil) throws {
            self.status = status; self.idm = idm; self.accessCode = accessCode
            try validate()
        }

        fileprivate func validate() throws {
            if status != .scanned {
                guard idm == nil, accessCode == nil else { throw Failure.invalidResult }; return
            }
            if let idm, accessCode == nil, idm.count == 8, idm.contains(where: { $0 != 0 }) { return }
            if idm == nil, let accessCode, accessCode.utf8.count == 20,
               accessCode.utf8.allSatisfy({ (48...57).contains($0) }) { return }
            throw Failure.invalidResult
        }
    }

    public struct Transaction {
        public let request: Request
        public let ticket: UInt64
        public private(set) var consumed = false
        private let key: Curve25519.KeyAgreement.PrivateKey

        public init(ticket: UInt64, now: Date = Date()) throws {
            guard ticket > 0 else { throw Failure.wrongPage }
            key = Curve25519.KeyAgreement.PrivateKey()
            request = Request(key: key.publicKey, now: now)
            self.ticket = ticket
        }

        public mutating func consume(_ url: URL, currentTicket: UInt64, now: Date = Date()) throws -> Result {
            guard !consumed else { throw Failure.consumed }
            try request.validate(now: now)
            guard currentTicket == ticket else { throw Failure.wrongPage }
            let query = try CardAppHandoff.query(url, schemes: ["airmaidx"], host: "card-return",
                                               keys: ["v", "id", "key", "box"])
            guard query["v"] == "1", UUID(uuidString: query["id"] ?? "") == request.id,
                  let peerData = decode(query["key"] ?? ""), peerData.count == 32,
                  let box = decode(query["box"] ?? ""), box.count <= 512 else { throw Failure.invalidResult }
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerData)
            let secret = try key.sharedSecretFromKeyAgreement(with: peer)
            let symmetric = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: request.context,
                                                           sharedInfo: Data("scan-result".utf8), outputByteCount: 32)
            let payload = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: symmetric,
                                           authenticating: request.context)
            let result = try JSONDecoder().decode(Result.self, from: payload)
            try result.validate()
            consumed = true
            return result
        }
    }

    private static func query(_ url: URL, schemes: Set<String>, host: String, keys: Set<String>) throws -> [String: String] {
        guard url.absoluteString.utf8.count <= 2048, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              schemes.contains(parts.scheme ?? ""), parts.host == host, parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == keys.count else { throw Failure.invalidURL }
        var query: [String: String] = [:]
        for item in items {
            guard keys.contains(item.name), query[item.name] == nil, let value = item.value else { throw Failure.invalidURL }
            query[item.name] = value
        }
        return query
    }

    private static func makeURL(scheme: String, host: String, items: [String: String]) -> URL {
        var url = URLComponents(); url.scheme = scheme; url.host = host
        url.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return url.url!
    }
    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func decode(_ string: String) -> Data? {
        guard !string.isEmpty, string.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let base = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
    }
}
