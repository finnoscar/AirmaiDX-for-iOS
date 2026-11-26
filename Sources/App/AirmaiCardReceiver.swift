import Combine
import CryptoKit
import Foundation
import Network
import Security

@MainActor
final class AirmaiCardReceiver: ObservableObject {
    @Published private(set) var code: String?
    @Published private(set) var pairedCount = 0
    @Published private(set) var ready = false
    @Published private(set) var failed = false
    var presentCard: ((String) -> String?)?

    private struct IdentityData: Codable { let key: Data; let certificate: Data }
    private struct PairRequest: Decodable { let code: String; let deviceName: String }
    private struct CardRequest: Decodable {
        struct Card: Decodable { let accessCode: String? }
        let version: Int
        let requestID: UUID
        let issuedAt: Date
        let card: Card
    }
    private let store: String
    private let deviceName: String
    private var clients: Set<Data>
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ReaderHTTPConnection] = [:]
    private var expiration: Task<Void, Never>?
    private var attempts = 0
    private var recentlySeen: [UUID: Date] = [:]
    private var foreground = false

    init(deviceName: String = "AirmaiDX iPad", store: String = "com.airmai.AirmaiDX.runtime.card-receiver") {
        self.deviceName = deviceName
        self.store = store
        clients = Self.load(Set<Data>.self, service: store, account: "clients") ?? []
        pairedCount = clients.count
    }

    var hasPairedDevice: Bool { pairedCount > 0 }

    func setForeground(_ value: Bool) {
        guard value != foreground else { return }
        foreground = value
        if value, hasPairedDevice { start() }
        if !value { stop() }
    }

    func generateCode() {
        guard foreground else { return }
        failed = false
        attempts = 0
        code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        expiration?.cancel()
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.clearCode()
            if self?.hasPairedDevice == false { self?.stop() }
        }
        start()
    }

    func revokeAll() {
        guard Self.save(Set<Data>(), service: store, account: "clients") else { failed = true; return }
        clients.removeAll()
        pairedCount = 0
        stop()
    }

    private func clearCode() {
        expiration?.cancel()
        expiration = nil
        code = nil
    }

    private func stop() {
        clearCode()
        let previous = listener
        listener = nil
        previous?.cancel()
        ready = false
        let previousConnections = Array(connections.values)
        connections.removeAll()
        for connection in previousConnections { connection.close() }
    }

    private func start() {
        guard listener == nil else { return }
        do {
            let (identity, fingerprint) = try makeIdentity()
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
            let listener = try NWListener(using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
            listener.service = NWListener.Service(name: deviceName, type: "_airmai-card._tcp", domain: "local.", txtRecord: NWTXTRecord(["v": "1", "fp": fingerprint, "kind": "ipad"]))
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready: self.ready = true; self.failed = false
                    case .waiting: self.ready = false; self.failed = true
                    case .failed: self.stop(); self.failed = true
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self, self.listener != nil, self.connections.count < 8 else { connection.cancel(); return }
                    let id = ObjectIdentifier(connection)
                    let client = ReaderHTTPConnection(connection: connection, handle: { [weak self] request in
                        self?.handle(request) ?? (503, ["error": "unavailable"])
                    }, onClose: { [weak self] in self?.connections.removeValue(forKey: id) })
                    self.connections[id] = client
                    client.start()
                }
            }
            self.listener = listener
            listener.start(queue: .main)
        } catch {
            stop()
            failed = true
        }
    }

    private func handle(_ request: ReaderHTTPConnection.Request) -> (Int, [String: String]) {
        func rejected(_ error: String, status: Int = 422) -> (Int, [String: String]) { (status, ["error": error]) }
        switch request.path {
        case "/v1/pair":
            guard let code, attempts < 5 else { return rejected("expiredCode") }
            guard let body = try? JSONDecoder().decode(PairRequest.self, from: request.body),
                  body.code.utf8.count == 6, body.deviceName.utf8.count <= 320 else { return rejected("invalidRequest", status: 400) }
            guard body.code == code else {
                attempts += 1
                // Keep the existing expiry task so the unpaired listener shuts down.
                if attempts >= 5 { self.code = nil }
                return rejected("invalidCode")
            }
            guard clients.count < 8 else { return rejected("tooManyDevices") }
            var bytes = Data(count: 32)
            guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else {
                return rejected("unavailable", status: 503)
            }
            let token = Self.hex(bytes)
            var updated = clients
            updated.insert(Data(SHA256.hash(data: Data(token.utf8))))
            guard Self.save(updated, service: store, account: "clients") else { return rejected("unavailable", status: 503) }
            clients = updated
            pairedCount = clients.count
            clearCode()
            return (200, ["name": deviceName, "token": token])
        case "/v1/card":
            guard let authorization = request.authorization, authorization.hasPrefix("Bearer "),
                  authorization.utf8.count == 71,
                  clients.contains(Data(SHA256.hash(data: Data(authorization.dropFirst(7).utf8)))) else {
                return rejected("unauthorized", status: 401)
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let now = Date()
            guard let body = try? decoder.decode(CardRequest.self, from: request.body), body.version == 1,
                  abs(body.issuedAt.timeIntervalSince(now)) <= 30 else { return rejected("invalidCard") }
            guard let accessCode = body.card.accessCode else { return rejected("accessCodeRequired") }
            guard accessCode.utf8.count == 20, accessCode.utf8.allSatisfy({ (48...57).contains($0) }) else { return rejected("invalidCard") }
            recentlySeen = recentlySeen.filter { now.timeIntervalSince($0.value) < 60 }
            guard recentlySeen[body.requestID] == nil else { return rejected("duplicateRequest") }
            guard recentlySeen.count < 256 else { return rejected("readerBusy") }
            guard let presentCard else { return rejected("readerNotReady") }
            if let error = presentCard(accessCode) { return rejected(error) }
            recentlySeen[body.requestID] = now
            return (200, ["requestID": body.requestID.uuidString, "status": "queued"])
        default: return rejected("notFound", status: 404)
        }
    }

    private func makeIdentity() throws -> (sec_identity_t, String) {
        let saved: IdentityData
        if let existing = Self.load(IdentityData.self, service: store, account: "identity") {
            saved = existing
        } else {
            let key = P256.Signing.PrivateKey()
            saved = IdentityData(key: key.x963Representation, certificate: try ReaderCertificate.make(using: key))
            guard Self.save(saved, service: store, account: "identity") else { throw CocoaError(.fileWriteUnknown) }
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
                          kSecAttrKeySizeInBits: 256 as CFNumber] as CFDictionary
        guard let key = SecKeyCreateWithData(saved.key as CFData, attributes, nil),
              let certificate = SecCertificateCreateWithData(nil, saved.certificate as CFData),
              let identity = SecIdentityCreate(nil, certificate, key),
              let tlsIdentity = sec_identity_create(identity) else { throw CocoaError(.fileReadCorruptFile) }
        return (tlsIdentity, Self.hex(Data(SHA256.hash(data: saved.certificate))))
    }

    private static func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    private static func load<T: Decodable>(_ type: T.Type, service: String, account: String) -> T? {
        var query = query(service, account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    private static func save<T: Encodable>(_ value: T, service: String, account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        var fields = query(service, account)
        let update = [kSecValueData as String: data]
        let result = SecItemUpdate(fields as CFDictionary, update as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        fields[kSecValueData as String] = data
        fields[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(fields as CFDictionary, nil) == errSecSuccess
    }
}

/// A single bounded HTTP/1.1 request on a TLS connection. AirmaiCard sends a
/// small JSON POST with a fixed Content-Length and never streams the body.
@MainActor
private final class ReaderHTTPConnection {
    struct Request { let path: String; let authorization: String?; let body: Data }
    private static let separator = Data([13, 10, 13, 10])
    private let connection: NWConnection
    private let handle: (Request) -> (Int, [String: String])
    private let onClose: () -> Void
    private var buffer = Data()
    private var timeout: Task<Void, Never>?
    private var closed = false

    init(connection: NWConnection, handle: @escaping (Request) -> (Int, [String: String]), onClose: @escaping () -> Void) {
        self.connection = connection
        self.handle = handle
        self.onClose = onClose
    }

    func start() {
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.close()
        }
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.receive()
                case .failed, .cancelled: self?.close()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    func close() {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        connection.cancel()
        onClose()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data { self.buffer.append(data) }
                self.process(complete: complete || error != nil)
            }
        }
    }

    private func process(complete: Bool) {
        guard let separator = buffer.range(of: Self.separator) else {
            if buffer.count > 4096 || complete { close() } else { receive() }
            return
        }
        guard separator.lowerBound <= 4096, let header = String(data: buffer[..<separator.lowerBound], encoding: .ascii) else {
            reply(400, ["error": "invalidRequest"]); return
        }
        let lines = header.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, fields[parts[0].lowercased()] == nil else {
                reply(400, ["error": "invalidRequest"]); return
            }
            fields[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        guard start.count == 3, start[0] == "POST", start[2] == "HTTP/1.1" || start[2] == "HTTP/1.0",
              fields["transfer-encoding"] == nil, fields["content-type"]?.lowercased() == "application/json",
              let length = Int(fields["content-length"] ?? ""), (1...8192).contains(length) else {
            reply(400, ["error": "invalidRequest"]); return
        }
        let end = separator.upperBound + length
        if buffer.count < end {
            if complete { close() } else { receive() }
            return
        }
        guard buffer.count == end else { reply(400, ["error": "invalidRequest"]); return }
        let (status, message) = handle(Request(path: String(start[1]), authorization: fields["authorization"], body: Data(buffer[separator.upperBound..<end])))
        reply(status, message)
    }

    private func reply(_ status: Int, _ message: [String: String]) {
        let phrase = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 422: "Unprocessable Content", 503: "Service Unavailable"][status] ?? "Error"
        guard let json = try? JSONEncoder().encode(message) else { close(); return }
        var response = Data("HTTP/1.1 \(status) \(phrase)\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(json)
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
    }
}

/// A named-curve P-256 self-signed certificate for the existing pinned TLS
/// protocol. Store the generated DER with the key so the pin survives relaunch.
private enum ReaderCertificate {
    static func make(using key: P256.Signing.PrivateKey) throws -> Data {
        let signatureAlgorithm = Data([0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])
        let publicKeyAlgorithm = Data([0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                                       0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07])
        let name = der(0x30, der(0x31, der(0x30, Data([0x06, 0x03, 0x55, 0x04, 0x03]) + der(0x0c, Data("AirmaiDX Reader".utf8)))))
        let serial = Data([1] + withUnsafeBytes(of: UUID().uuid, Array.init))
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMddHHmmss'Z'"
        let validity = der(0x30, der(0x18, Data(format.string(from: Date().addingTimeInterval(-86400)).utf8))
                           + der(0x18, Data(format.string(from: Date().addingTimeInterval(10 * 365 * 86400)).utf8)))
        let publicKey = der(0x30, publicKeyAlgorithm + der(0x03, Data([0]) + key.publicKey.x963Representation))
        let body = der(0x30, der(0xa0, der(0x02, Data([2]))) + der(0x02, serial) + signatureAlgorithm + name + validity + name + publicKey)
        return der(0x30, body + signatureAlgorithm + der(0x03, Data([0]) + (try key.signature(for: body)).derRepresentation))
    }

    private static func der(_ tag: UInt8, _ content: Data) -> Data {
        if content.count < 128 { return Data([tag, UInt8(content.count)]) + content }
        if content.count < 256 { return Data([tag, 0x81, UInt8(content.count)]) + content }
        return Data([tag, 0x82, UInt8(content.count >> 8), UInt8(truncatingIfNeeded: content.count)]) + content
    }
}
