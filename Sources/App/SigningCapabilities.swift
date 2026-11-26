import Foundation

@_silgen_name("airmai_signing_entitlement")
private func signingEntitlement(_ key: UnsafePointer<CChar>, _ value: UnsafePointer<CChar>?) -> Int32

@_silgen_name("airmai_process_address_limit")
private func processAddressLimit() -> UInt64

struct SigningCapabilities {
    static let current = Self()
    let personalBuild = Bundle.main.object(forInfoDictionaryKey: "AirmaiSigningFlavor") as? String == "personal"
    let allowsDebugger = Self.entitlement("get-task-allow")
    let extendedAddressing = Self.entitlement("com.apple.developer.kernel.extended-virtual-addressing")
    let increasedMemory = Self.entitlement("com.apple.developer.kernel.increased-memory-limit")
    let localNFC = Self.entitlement("com.apple.developer.nfc.readersession.formats", value: "TAG")
    let packetTunnel = Self.entitlement("com.apple.developer.networking.networkextension", value: "packet-tunnel-provider")

    var canUseLocalNFC: Bool { !personalBuild && localNFC != false }

    var diagnosticDetails: [String: String] {
        func describe(_ value: Bool?) -> String { value.map(String.init) ?? "unknown" }
        return ["signingFlavor": personalBuild ? "personal" : "standard",
                "allowsDebugger": describe(allowsDebugger),
                "extendedAddressing": describe(extendedAddressing),
                "increasedMemory": describe(increasedMemory),
                "localNFC": describe(localNFC), "packetTunnel": describe(packetTunnel),
                "addressLimit": String(processAddressLimit())]
    }

    private static func entitlement(_ key: String, value: String? = nil) -> Bool? {
        #if targetEnvironment(simulator)
        return nil
        #else
        let result = key.withCString { key in
            if let value { return value.withCString { signingEntitlement(key, $0) } }
            return signingEntitlement(key, nil)
        }
        return result < 0 ? nil : result == 1
        #endif
    }
}
