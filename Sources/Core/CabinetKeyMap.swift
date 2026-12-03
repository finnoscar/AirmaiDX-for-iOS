import Foundation

/// USB HID keyboard usages, independent of the device's language and layout.
public struct CabinetKeyMap: Codable, Equatable, Sendable {
    private static let factoryKeys = [0x1A, 0x08, 0x07, 0x06, 0x1B, 0x1D, 0x04, 0x14, 0x28]
    public private(set) var codes: [Int]

    public init() { codes = Self.factoryKeys }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let saved = try container.decode([Int].self)
        codes = saved.count == Self.factoryKeys.count && Set(saved).count == saved.count
            && saved.allSatisfy(Self.isMappable) ? saved : Self.factoryKeys
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(codes)
    }

    public static func isMappable(_ code: Int) -> Bool { (4...0xDF).contains(code) }

    public mutating func assign(_ code: Int, to slot: Int) {
        guard codes.indices.contains(slot), Self.isMappable(code), codes[slot] != code else { return }
        if let existing = codes.firstIndex(of: code) {
            codes.swapAt(existing, slot)
        } else {
            codes[slot] = code
        }
    }

    public func signal(for code: Int) -> UInt64 {
        guard let index = codes.firstIndex(of: code) else { return 0 }
        // 33 touch sensors, then eight bezel buttons and the Select input.
        return 1 << (33 + index)
    }
}
