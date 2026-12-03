import AirmaiDXRuntimeCore
import CoreMIDI
import Foundation
import Network
import UIKit

/// USB MIDI transport for firmware that exposes the Airmai cabinet protocol.
/// It doesn't try to open macOS /dev/cu.* devices from the iOS sandbox.
@MainActor
final class MobileCabinetLink {
    private struct Endpoints: Equatable {
        let source: MIDIEndpointRef
        let destination: MIDIEndpointRef
    }

    private let directory: URL
    private let allowHDX: Bool
    private let allowADX: Bool
    private let useLights: Bool
    private let onTouch: (UInt64) -> Void
    private let onButtons: (UInt64) -> Void
    private var client: MIDIClientRef = 0
    private var input: MIDIPortRef = 0
    private var output: MIDIPortRef = 0
    private var endpoints: Endpoints?
    private var attachmentID: UInt = 0
    private var poll: Task<Void, Never>?
    private var fragments = [UInt8]()
    private var receiving = false
    private var mode: CabinetWire.Message?
    private var lastTouch: ContinuousClock.Instant?
    private var lastButtons: ContinuousClock.Instant?
    private var lastRequest: ContinuousClock.Instant?
    private var inbox: CabinetLEDInbox?
    private let clock = ContinuousClock()

    init(directory: URL, allowHDX: Bool, allowADX: Bool, useLights: Bool,
         onTouch: @escaping (UInt64) -> Void, onButtons: @escaping (UInt64) -> Void) {
        self.directory = directory
        self.allowHDX = allowHDX
        self.allowADX = allowADX
        self.useLights = useLights
        self.onTouch = onTouch
        self.onButtons = onButtons
    }

    func start() {
        guard MIDIClientCreateWithBlock("AirmaiDX Cabinet" as CFString, &client, nil) == noErr,
              MIDIOutputPortCreate(client, "Cabinet Output" as CFString, &output) == noErr,
              MIDIInputPortCreateWithProtocol(client, "Cabinet Input" as CFString, ._1_0, &input, { [weak self] list, context in
                  let words = Self.systemExclusiveWords(list)
                  guard !words.isEmpty, let context else { return }
                  let attachment = UInt(bitPattern: context)
                  let receivedAt = ContinuousClock().now
                  DispatchQueue.main.async { [weak self] in
                      self?.receive(words, attachment: attachment, receivedAt: receivedAt)
                  }
              }) == noErr else { stop(); return }
        poll = Task { [weak self] in
            var nextRefresh = ContinuousClock().now
            while let self, !Task.isCancelled {
                if UIApplication.shared.applicationState != .active {
                    if self.endpoints != nil { self.detach() }
                    nextRefresh = self.clock.now
                } else {
                    let now = self.clock.now
                    if now >= nextRefresh {
                        self.refreshEndpoints()
                        nextRefresh = now + .milliseconds(250)
                    }
                    self.checkTouchDeadline()
                }
                do { try await Task.sleep(for: .milliseconds(self.endpoints == nil ? 250 : 25)) } catch { return }
            }
        }
    }

    func stop() {
        poll?.cancel()
        poll = nil
        detach()
        if client != 0 { MIDIClientDispose(client) }
        client = 0
        input = 0
        output = 0
    }

    private func refreshEndpoints() {
        let next = Self.findEndpoints()
        guard endpoints != next else { return }
        detach()
        guard let next, MIDIPortConnectSource(input, next.source, UnsafeMutableRawPointer(bitPattern: attachmentID)) == noErr else { return }
        endpoints = next
    }

    private func detach() {
        attachmentID &+= 1
        if useLights && mode == .hdxTouch {
            for command in CabinetWire.lightsOff { send(.hdxLights, command) }
        }
        if let endpoints { MIDIPortDisconnectSource(input, endpoints.source) }
        endpoints = nil
        inbox?.stop()
        inbox = nil
        fragments.removeAll(keepingCapacity: true)
        receiving = false
        if lastTouch != nil { onTouch(0) }
        lastTouch = nil
        if lastButtons != nil { onButtons(0) }
        lastButtons = nil
        lastRequest = nil
        mode = nil
    }

    private func checkTouchDeadline() {
        guard endpoints != nil else { return }
        let now = clock.now
        if let lastTouch, lastTouch.duration(to: now) > .milliseconds(200) {
            onTouch(0)
            self.lastTouch = nil
        }
        if let lastButtons, lastButtons.duration(to: now) > .milliseconds(200) {
            onButtons(0)
            self.lastButtons = nil
        }
        // The bridge keeps a bounded lease. If the phone goes away, the
        // bridge can turn off lights even when USB delivery is already gone.
        if lastRequest.map({ $0.duration(to: now) >= .milliseconds(500) }) ?? true {
            lastRequest = now
            send(.startTouch, [])
        }
    }

    private func receive(_ words: [UInt32], attachment: UInt, receivedAt: ContinuousClock.Instant) {
        guard endpoints != nil, attachment == attachmentID, UIApplication.shared.applicationState == .active,
              receivedAt.duration(to: clock.now) <= .milliseconds(200) else { return }
        for index in stride(from: 0, to: words.count, by: 2) {
            let first = words[index], second = words[index + 1]
            let status = Int(first >> 20 & 15)
            let count = Int(first >> 16 & 15)
            guard status <= 3, count <= 6 else { fragments.removeAll(); receiving = false; continue }
            if status <= 1 { fragments.removeAll(keepingCapacity: true); receiving = true }
            guard receiving, fragments.count + count <= CabinetWire.maxMessageSize else {
                receiving = false
                continue
            }
            let values = [UInt8(truncatingIfNeeded: first >> 8), UInt8(truncatingIfNeeded: first),
                          UInt8(truncatingIfNeeded: second >> 24), UInt8(truncatingIfNeeded: second >> 16),
                          UInt8(truncatingIfNeeded: second >> 8), UInt8(truncatingIfNeeded: second)]
            fragments.append(contentsOf: values.prefix(count))
            if status == 0 || status == 3 {
                receiving = false
                if let (kind, payload) = CabinetWire.decode(fragments) { accept(kind, payload: payload, receivedAt: receivedAt) }
            }
        }
    }

    private func accept(_ kind: CabinetWire.Message, payload: [UInt8], receivedAt: ContinuousClock.Instant) {
        if kind == .buttons {
            guard mode != nil, let state = CabinetWire.buttons(payload) else { return }
            lastButtons = receivedAt
            onButtons(state)
            return
        }
        guard (kind == .hdxTouch && allowHDX) || (kind == .adxTouch && allowADX),
              mode == nil || mode == kind, let state = CabinetWire.touch(payload, mode: kind) else { return }
        if mode == nil {
            mode = kind
            if kind == .hdxTouch, useLights {
                let listener = CabinetLEDInbox(directory: directory) { [weak self] command in
                    guard let self, self.mode == .hdxTouch, UIApplication.shared.applicationState == .active else { return }
                    self.send(.hdxLights, command)
                }
                inbox = listener.start() ? listener : nil
            }
        }
        lastTouch = receivedAt
        onTouch(state)
    }

    private func send(_ kind: CabinetWire.Message, _ payload: [UInt8]) {
        guard let destination = endpoints?.destination, let bytes = CabinetWire.encode(kind, payload) else { return }
        var events = MIDIEventList()
        let size = MemoryLayout<MIDIEventList>.size
        withUnsafeMutablePointer(to: &events) { list in
            var packet: UnsafeMutablePointer<MIDIEventPacket>? = MIDIEventListInit(list, ._1_0)
            for offset in stride(from: 0, to: bytes.count, by: 6) {
                let chunk = bytes[offset..<min(offset + 6, bytes.count)]
                let starts = offset == 0, ends = offset + chunk.count == bytes.count
                let status: UInt32 = starts ? (ends ? 0 : 1) : (ends ? 3 : 2)
                var words: [UInt32] = [0x3000_0000 | status << 20 | UInt32(chunk.count) << 16, 0]
                for (index, value) in chunk.enumerated() {
                    let word = index < 2 ? 0 : 1
                    let shift = index < 2 ? 8 * (1 - index) : 8 * (5 - index)
                    words[word] |= UInt32(value) << shift
                }
                guard let current = packet else { return }
                packet = MIDIEventListAdd(list, size, current, 0, 2, words)
            }
            if packet != nil { MIDISendEventList(output, destination, list) }
        }
    }

    private static func findEndpoints() -> Endpoints? {
        var found: Endpoints?
        for index in 0..<MIDIGetNumberOfDevices() {
            let device = MIDIGetDevice(index)
            var name: Unmanaged<CFString>?
            guard MIDIObjectGetStringProperty(device, kMIDIPropertyName, &name) == noErr,
                  let value = name?.takeRetainedValue(), value as String == CabinetWire.endpointName else { continue }
            var offline: Int32 = 0
            guard MIDIObjectGetIntegerProperty(device, kMIDIPropertyOffline, &offline) != noErr || offline == 0 else { continue }
            for entityIndex in 0..<MIDIDeviceGetNumberOfEntities(device) {
                let entity = MIDIDeviceGetEntity(device, entityIndex)
                guard MIDIEntityGetNumberOfSources(entity) == 1, MIDIEntityGetNumberOfDestinations(entity) == 1 else { continue }
                let source = MIDIEntityGetSource(entity, 0), destination = MIDIEntityGetDestination(entity, 0)
                guard source != 0, destination != 0 else { continue }
                if found != nil { return nil } // Don't guess between two cabinets.
                found = Endpoints(source: source, destination: destination)
            }
        }
        return found
    }

    /// Copy only group-zero SysEx words before Core MIDI releases the callback's buffer.
    nonisolated private static func systemExclusiveWords(_ list: UnsafePointer<MIDIEventList>) -> [UInt32] {
        guard let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \.packet),
              let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \.words) else { return [] }
        var pointer = UnsafeRawPointer(list).advanced(by: packetOffset)
        var result = [UInt32]()
        let lengths = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]
        for _ in 0..<list.pointee.numPackets {
            let packet = pointer.assumingMemoryBound(to: MIDIEventPacket.self)
            let count = Int(packet.pointee.wordCount)
            let words = pointer.advanced(by: wordsOffset).assumingMemoryBound(to: UInt32.self)
            var index = 0
            while index < count {
                let first = words[index]
                // UMP message lengths are determined by their type nibble.
                let length = lengths[Int(first >> 28)]
                guard index + length <= count else { return [] }
                if first >> 24 == 0x30 {
                    guard result.count < 256 else { return [] }
                    result.append(first)
                    result.append(words[index + 1])
                }
                index += length
            }
            pointer = pointer.advanced(by: wordsOffset + count * MemoryLayout<UInt32>.stride)
        }
        return result
    }
}

/// Carries only the game's whitelisted RGB commands, over authenticated loopback.
@MainActor
private final class CabinetLEDInbox {
    private let marker: URL
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private let send: ([UInt8]) -> Void
    private var listener: NWListener?
    private var client: NWConnection?

    init(directory: URL, send: @escaping ([UInt8]) -> Void) {
        marker = directory.appendingPathComponent("cabinet-led")
        self.send = send
    }

    func start() -> Bool {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { return false }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard case .ready = state, let self, self.listener === listener, let port = listener?.port else { return }
                try? "\(port.rawValue)\n\(self.token)\n".write(to: self.marker, atomically: true, encoding: .utf8)
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                self.client?.cancel()
                self.client = connection
                connection.start(queue: .main)
                self.receive(on: connection)
            }
        }
        listener.start(queue: .main)
        return true
    }

    func stop() {
        listener?.cancel()
        listener = nil
        client?.cancel()
        client = nil
        try? FileManager.default.removeItem(at: marker)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.client === connection, error == nil else { return }
                if let data { self.forward(data) }
                self.receive(on: connection)
            }
        }
    }

    private func forward(_ data: Data) {
        guard data.count <= 1024, data.starts(with: token.utf8) else { return }
        var commands = [[UInt8]]()
        var offset = 32
        while offset < data.count {
            let length = Int(data[offset])
            offset += 1
            guard length > 0, offset + length <= data.count else { return }
            let command = Array(data[offset..<offset + length])
            guard CabinetWire.validHDXLight(command) else { return }
            commands.append(command)
            offset += length
        }
        commands.forEach(send)
    }
}
