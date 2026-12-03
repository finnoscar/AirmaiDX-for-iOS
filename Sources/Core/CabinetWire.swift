import Foundation

public enum CabinetWire {
    public enum Message: UInt8, Sendable {
        case startTouch = 1
        case hdxTouch = 2
        case adxTouch = 3
        case hdxLights = 4
        case buttons = 5
    }

    public static let endpointName = "Airmai Cabinet"
    public static let maxPayload = 9
    // 0x7D is the non-commercial/development SysEx ID. Followed by
    // "AMDX", protocol version, message type, and an 8-bit payload in nibbles.
    private static let header: [UInt8] = [0x7D, 0x41, 0x4D, 0x44, 0x58, 1]
    public static let maxMessageSize = 25
    public static let touchMask: UInt64 = (1 << 35) - 1

    public static func encode(_ message: Message, _ payload: [UInt8]) -> [UInt8]? {
        guard payload.count <= maxPayload else { return nil }
        return header + [message.rawValue] + payload.flatMap { [$0 >> 4, $0 & 15] }
    }

    public static func decode(_ bytes: [UInt8]) -> (Message, [UInt8])? {
        guard bytes.count >= header.count + 1, bytes.count <= maxMessageSize,
              bytes.starts(with: header), let message = Message(rawValue: bytes[header.count]) else { return nil }
        let body = bytes.dropFirst(header.count + 1)
        guard body.count.isMultiple(of: 2), body.allSatisfy({ $0 < 16 }) else { return nil }
        return (message, stride(from: body.startIndex, to: body.endIndex, by: 2).map {
            body[$0] << 4 | body[$0 + 1]
        })
    }

    /// The payload is one complete nine-byte serial report read by the
    /// accessory. HDX tolerates status bits, while ADX verifies all groups.
    public static func touch(_ frame: [UInt8], mode: Message) -> UInt64? {
        guard frame.count == 9, frame[0] == 0x28, frame[8] == 0x29,
              mode == .hdxTouch || mode == .adxTouch else { return nil }
        if mode == .adxTouch, !frame[1..<7].allSatisfy({ $0 <= 31 }) || frame[7] > 15 { return nil }
        var state: UInt64 = 0
        for index in 0..<7 {
            state |= UInt64(frame[index + 1] & 31) << (5 * index)
        }
        return state
    }

    public static let lightsOff: [[UInt8]] = [[0x32, 0, 8, 0, 0, 0, 0, 0], [0x3C]]

    public static func buttons(_ payload: [UInt8]) -> UInt64? {
        guard payload.count == 2, payload[1] <= 1 else { return nil }
        return (UInt64(payload[0]) | UInt64(payload[1]) << 8) << 33
    }

    /// Same volatile player-1 RGB commands as the Mac HDX LED bridge.
    public static func validHDXLight(_ bytes: [UInt8]) -> Bool {
        switch (bytes.first, bytes.count) {
        case (0x31, 5): return bytes[1] < 8
        case (0x32, 8), (0x33, 8): return bytes[1] < bytes[2] && bytes[2] <= 8 && bytes[3] == 0
        case (0x3C, 1): return true
        default: return false
        }
    }
}
