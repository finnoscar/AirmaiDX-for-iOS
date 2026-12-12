@preconcurrency import CoreNFC
import Foundation
import Network
import UIKit
import AirmaiDXRuntimeCore

// Core NFC supplies both objects on its delegate queue and requires the same
// session object in its connect callback and invalidation calls.
private struct MobileNFCCallback: @unchecked Sendable {
    let session: NFCTagReaderSession
    let tag: any NFCFeliCaTag
}

/// Foreground-only input for the currently running Wine prefix. Native NFC
/// delivers an IDm; an explicitly provided access code uses the Aime reader ABI.
@MainActor
final class MobileGameIO: NSObject {
    private var directory: URL?
    private var touchFile: URL?
    private let touchWriter = MobileTouchWriter()
    private var held: UInt64 = 0
    private var screenHeld: UInt64 = 0
    private var cabinetHeld: UInt64 = 0
    private var wiredButtons: UInt64 = 0
    private var physicalTouch: UInt64 = 0
    private var physicalCounters = [UInt8](repeating: 0, count: 35)
    private var selectHeld = false
    private var counters = [UInt8](repeating: 0, count: 42)
    private var epoch: UInt8 = 0
    private var heartbeat: Timer?
    private var selectRelease: Task<Void, Never>?
    private var session: NFCTagReaderSession?
    private var receipt: Task<Void, Never>?
    private var remoteCardTicket: UInt64?
    private var coinDelivery: Task<Void, Never>?
    private var lastCoinRequest = Date.distantPast
    private var prompt = GameCardPrompt()
    private var activeTicket: UInt64?
    private(set) var cardPageTicket: UInt64?
    private(set) var scanDiagnostic = "idle"
    private(set) var scanTrigger: String?
    private(set) var readerEnabled = false
    var onCardStatus: ((String?) -> Void)?
    var onCoinStatus: ((String?) -> Void)?
    var onNFCUnavailable: ((_ manual: Bool) -> Void)?
    var currentCardTicket: UInt64 { directory.flatMap(Self.readCardTicket(in:)) ?? 0 }
    private var qrInbox: MobileQRInbox?
    private(set) var qrPageTicket: UInt64 = 0
    var qrConfigured: Bool { qrInbox != nil }


    func configure(directory: URL, touch: Bool, reader: Bool, qr: Bool = false) async {
        stop()
        self.directory = directory
        readerEnabled = reader
        touchFile = touch ? directory.appendingPathComponent("touch") : nil
        // Initialization must finish before the guest loads its touch adapter.
        if let touchFile { await touchWriter.initialize(touchPacket(), at: touchFile) }
        if qr {
            let inbox = MobileQRInbox(directory: directory)
            if await inbox.start() { qrInbox = inbox }
        }
    }

    func setTouch(_ state: UInt64) {
        screenHeld = state & ((1 << 41) - 1)
        updateInput()
    }

    func setCabinetKeys(_ state: UInt64) {
        cabinetHeld = state & (((1 << 9) - 1) << 33)
        updateInput()
    }

    func setWiredButtons(_ state: UInt64) {
        wiredButtons = state & (((1 << 9) - 1) << 33)
        updateInput()
    }

    func setCabinetTouch(_ state: UInt64) {
        guard touchFile != nil else { return }
        let next = state & CabinetWire.touchMask
        guard next != physicalTouch else { return }
        var pressed = next & ~physicalTouch
        while pressed != 0 {
            physicalCounters[pressed.trailingZeroBitCount] &+= 1
            pressed &= pressed - 1
        }
        physicalTouch = next
        writeTouch()
        updateHeartbeat()
    }

    func releaseScreenTouch() {
        screenHeld = 0
        if cabinetHeld == 0 && wiredButtons == 0 && physicalTouch == 0 { releaseTouch() }
        else { updateInput() }
    }

    private func updateInput() {
        guard touchFile != nil else { return }
        setState(screenHeld | cabinetHeld | wiredButtons | (selectHeld ? 1 << 41 : 0))
    }

    func select() {
        selectRelease?.cancel()
        selectHeld = true
        updateInput()
        selectRelease = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            guard let self else { return }
            self.selectHeld = false
            self.updateInput()
        }
    }

    /// The guest adapter forwards this one-shot request to AquaMai's local,
    /// authenticated credit endpoint. It never enters the playfield touch mask.
    func addCoin() {
        guard let directory else {
            onCoinStatus?(String(localized: "投币服务尚未就绪。"))
            return
        }
        guard coinDelivery == nil, Date().timeIntervalSince(lastCoinRequest) > 0.5 else { return }
        lastCoinRequest = Date()
        onCoinStatus?(String(localized: "正在投币…"))
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("coin-ready"))
        try? Data(UUID().uuidString.utf8).write(
            to: directory.appendingPathComponent("coin-request"), options: .atomic)
        coinDelivery = Task { [weak self] in
            for _ in 0..<20 {
                guard let self, !Task.isCancelled else { return }
                if Self.ready("coin-ready", in: directory) {
                    self.coinDelivery = nil
                    self.onCoinStatus?(String(localized: "已添加一次点数。"))
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            self?.coinDelivery = nil
            self?.onCoinStatus?(String(localized: "投币服务未响应，请确认 AquaMai 已加载。"))
        }
    }

    func releaseTouch() {
        selectRelease?.cancel(); selectRelease = nil
        selectHeld = false
        screenHeld = 0
        cabinetHeld = 0
        wiredButtons = 0
        physicalTouch = 0
        held = 0
        epoch &+= 1
        heartbeat?.invalidate(); heartbeat = nil
        writeTouch()
    }

    func stop() {
        qrInbox?.stop(); qrInbox = nil; qrPageTicket = 0
        coinDelivery?.cancel(); coinDelivery = nil
        releaseTouch()
        let previous = session
        session = nil
        receipt?.cancel(); receipt = nil
        remoteCardTicket = nil
        previous?.invalidate()
        if let directory { try? FileManager.default.removeItem(at: directory.appendingPathComponent("card")) }
        if let directory { try? FileManager.default.removeItem(at: directory.appendingPathComponent("coin-request")) }
        readerEnabled = false; directory = nil; touchFile = nil
        prompt = GameCardPrompt()
        cardPageTicket = nil; activeTicket = nil
        scanDiagnostic = "idle"
        scanTrigger = nil
        onCardStatus?(nil)
        onCoinStatus?(nil)
    }

    private func setState(_ state: UInt64) {
        guard held != state else { return }
        var pressed = state & ~held
        while pressed != 0 {
            counters[pressed.trailingZeroBitCount] &+= 1
            pressed &= pressed - 1
        }
        held = state
        writeTouch()
        updateHeartbeat()
    }

    private func updateHeartbeat() {
        if held == 0 && physicalTouch == 0 { heartbeat?.invalidate(); heartbeat = nil }
        else if heartbeat == nil {
            let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.writeTouch() }
            }
            heartbeat = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func writeTouch() {
        guard let touchFile else { return }
        touchWriter.offer(touchPacket(), to: touchFile)
    }

    private func touchPacket() -> Data {
        var packet = Data("AMT1".utf8)
        packet.appendLE(Self.nowMilliseconds)
        packet.appendLE(held)
        packet.append(epoch)
        packet.append(contentsOf: counters)
        packet.append(0)
        packet.appendLE(physicalTouch)
        packet.append(contentsOf: physicalCounters)
        return packet
    }

    private static var nowMilliseconds: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    nonisolated static func ready(_ name: String, in directory: URL) -> Bool {
        let file = directory.appendingPathComponent(name)
        guard let time = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        return name != "reader-ready" || abs(time.timeIntervalSinceNow) < 4
    }

    nonisolated static func readCardTicket(in directory: URL) -> UInt64? { readTicket(named: "card-page", in: directory) }

    nonisolated static func readTicket(named name: String, in directory: URL) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: directory.appendingPathComponent(name)) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 21), bytes.count <= 20 else { return nil }
        return UInt64(String(decoding: bytes, as: UTF8.self))
    }

    func updateQRTicket(_ ticket: UInt64) {
        if ticket != qrPageTicket { qrInbox?.clear() }
        qrPageTicket = ticket
        if ticket > 0 { discardRemoteCard() }
    }

    func deliverQR(_ code: String, ticket: UInt64) -> Bool {
        guard ticket != 0, ticket == qrPageTicket,
              let directory, Self.readTicket(named: "qr-page", in: directory) == ticket else { return false }
        return qrInbox?.offer(code, ticket: ticket) == true
    }

    func updateCardPrompt(ticket: UInt64, scanLocally: Bool) {
        guard readerEnabled else { return }
        cardPageTicket = ticket
        if let remoteCardTicket, ticket != remoteCardTicket { discardRemoteCard() }
        if let activeTicket, ticket != activeTicket {
            let previous = session
            session = nil
            self.activeTicket = nil
            scanDiagnostic = "left-card-page"
            previous?.invalidate()
        }
        if scanLocally, prompt.shouldOpen(ticket: ticket, foreground: UIApplication.shared.applicationState == .active,
                             scannerIdle: session == nil && receipt == nil) {
            beginScan(ticket: ticket, automatic: true)
        }
    }

    func scan() {
        guard UIApplication.shared.applicationState == .active else { return }
        let ticket = directory.flatMap(Self.readCardTicket(in:)).flatMap { $0 > 0 ? $0 : nil }
        if let ticket { prompt.markOpened(ticket: ticket) }
        beginScan(ticket: ticket, automatic: false)
    }

    private func beginScan(ticket: UInt64?, automatic: Bool) {
        guard readerEnabled, directory != nil, session == nil, receipt == nil else { return }
        if !SigningCapabilities.current.canUseLocalNFC {
            scanDiagnostic = "nfc-signing-unavailable"
            onNFCUnavailable?(!automatic)
            onCardStatus?(String(localized: "当前安装签名不支持本机 NFC 刷卡。可使用游戏支持的扫码登录，或游客模式。")); return
        }
        guard NFCTagReaderSession.readingAvailable else {
            scanDiagnostic = "nfc-unavailable"
            onNFCUnavailable?(!automatic)
            onCardStatus?(String(localized: "这台设备无法使用 NFC 刷卡。")); return
        }
        guard let next = NFCTagReaderSession(pollingOption: [.iso18092], delegate: self, queue: nil) else {
            scanDiagnostic = "session-creation-failed"
            onNFCUnavailable?(!automatic)
            onCardStatus?(String(localized: "无法开启 NFC，请重试。")); return
        }
        // Reader polling and the native scanner are separate. Some guests are
        // waiting on their Aime connection even while showing the card page.
        releaseTouch()
        onCardStatus?(nil)
        activeTicket = ticket
        scanTrigger = automatic ? "automatic" : "manual"
        scanDiagnostic = "starting"
        session = next
        next.alertMessage = String(localized: "将 Aime 卡靠近 iPhone 顶部，保持不动。")
        next.begin()
    }

    private func deliver(idm: Data, session: NFCTagReaderSession) {
        guard self.session === session, let directory else { return }
        self.session = nil
        activeTicket = nil
        guard enqueueCard(idm, in: directory) else {
            scanDiagnostic = "handoff-write-failed"
            session.invalidate(errorMessage: String(localized: "未能将卡片交给游戏，请重试。"))
            return
        }
        session.alertMessage = String(localized: "已读取卡片，正在交给游戏。")
        session.invalidate()
    }

    func presentAimeAccessCode(_ accessCode: String) -> String? {
        guard readerEnabled, let directory, let ticket = cardPageTicket, ticket > 0,
              Self.readCardTicket(in: directory) == ticket,
              (Self.readTicket(named: "qr-page", in: directory) ?? 0) == 0, Self.ready("reader-ready", in: directory) else {
            return "readerNotReady"
        }
        guard session == nil, receipt == nil else { return "readerBusy" }
        let digits = Array(accessCode.utf8)
        guard digits.count == 20, digits.allSatisfy({ (48...57).contains($0) }) else { return "invalidCard" }
        let bcd = Data(stride(from: 0, to: digits.count, by: 2).map { ((digits[$0] - 48) << 4) | (digits[$0 + 1] - 48) })
        return enqueueCard(bcd, in: directory, forRemoteTicket: ticket) ? nil : "unavailable"
    }

    func presentAppCard(_ result: CardAppHandoff.Result, ticket: UInt64) -> String? {
        guard ticket > 0, ticket == currentCardTicket, ticket == cardPageTicket,
              readerEnabled, let directory,
              (Self.readTicket(named: "qr-page", in: directory) ?? 0) == 0,
              Self.ready("reader-ready", in: directory) else { return "readerNotReady" }
        guard session == nil, receipt == nil else { return "readerBusy" }
        if let accessCode = result.accessCode { return presentAimeAccessCode(accessCode) }
        guard result.status == .scanned, let idm = result.idm, idm.count == 8,
              idm.contains(where: { $0 != 0 }) else { return "invalidCard" }
        return enqueueCard(idm, in: directory, forRemoteTicket: ticket) ? nil : "unavailable"
    }

    func discardRemoteCard() {
        guard remoteCardTicket != nil, let directory else { return }
        remoteCardTicket = nil
        receipt?.cancel(); receipt = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("card"))
        onCardStatus?(nil)
    }

    private func enqueueCard(_ bytes: Data, in directory: URL, forRemoteTicket ticket: UInt64? = nil) -> Bool {
        let card = directory.appendingPathComponent("card")
        let ack = directory.appendingPathComponent("reader-ack")
        var event = Data()
        event.appendLE(Self.nowMilliseconds + 5000)
        if let ticket { event.appendLE(ticket) }
        event.append(bytes)
        do {
            if FileManager.default.fileExists(atPath: ack.path) { try FileManager.default.removeItem(at: ack) }
            try event.write(to: card, options: .atomic)
        } catch { return false }
        remoteCardTicket = ticket
        scanDiagnostic = "waiting-for-game"
        onCardStatus?(String(localized: "等待游戏读取卡片…"))
        receipt = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.receipt = nil; self?.remoteCardTicket = nil }
            }
            for _ in 0..<30 {
                do { try await Task.sleep(for: .milliseconds(170)) } catch { return }
                guard let self, self.directory == directory else { return }
                if FileManager.default.fileExists(atPath: ack.path) {
                    self.scanDiagnostic = "game-received-card"
                    self.onCardStatus?(String(localized: "游戏读卡器已收到卡片，请查看游戏提示。")); return
                }
            }
            guard let self, self.directory == directory else { return }
            try? FileManager.default.removeItem(at: card)
            let polling = Self.ready("reader-ready", in: directory)
            self.scanDiagnostic = polling ? "handoff-not-acknowledged" : "reader-not-polling"
            self.onCardStatus?(polling ? String(localized: "游戏未读取卡片。请停在刷卡页后重试。")
                                       : String(localized: "iPhone 已读到卡片，游戏读卡器没有响应。"))
        }
        return true
    }
}

extension MobileGameIO: NFCTagReaderSessionDelegate {
    nonisolated func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {
        Task { @MainActor in
            guard self.session === session else { return }
            self.scanDiagnostic = "active"
        }
    }

    nonisolated func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let code = (error as NSError).code
        let canceled = (error as? NFCReaderError)?.code == .readerSessionInvalidationErrorUserCanceled
        Task { @MainActor in
            guard self.session === session else { return }
            self.session = nil
            self.activeTicket = nil
            self.scanDiagnostic = canceled ? "canceled" : "nfc-error-\(code)"
            if !canceled { self.onNFCUnavailable?(self.scanTrigger == "manual") }
            if !canceled { self.onCardStatus?(String(localized: "NFC 扫描已结束（\(code)），请重试。")) }
        }
    }

    nonisolated func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard tags.count == 1 else {
            session.alertMessage = String(localized: "请只靠近一张卡片。")
            session.restartPolling(); return
        }
        guard let tag = tags.first, case .feliCa(let felica) = tag else {
            session.invalidate(errorMessage: String(localized: "这张卡不支持 FeliCa 刷卡。")); return
        }
        let callback = MobileNFCCallback(session: session, tag: felica)
        session.connect(to: tag) { [weak self, callback] error in
            guard error == nil else { callback.session.restartPolling(); return }
            let idm = callback.tag.currentIDm
            guard callback.tag.currentSystemCode == Data([0x88, 0xb4]), idm.count == 8,
                  idm.contains(where: { $0 != 0 }) else {
                callback.session.invalidate(errorMessage: String(localized: "这张卡不支持 FeliCa 游戏卡模式。")); return
            }
            Task { @MainActor in self?.deliver(idm: idm, session: callback.session) }
        }
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt64) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}

/// Serialize replacements and keep at most one pending packet. Every packet
/// includes all touch edge counters, so merging pending writes does not drop
/// taps. The lock never spans file I/O.
private final class MobileTouchWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airmai.touch", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: (Data, URL)?
    private var draining = false

    func initialize(_ packet: Data, at url: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                try? packet.write(to: url, options: .atomic)
                continuation.resume()
            }
        }
    }

    func offer(_ packet: Data, to url: URL) {
        let start = lock.withLock {
            pending = (packet, url)
            if draining { return false }
            draining = true
            return true
        }
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while let (packet, url) = next() { try? packet.write(to: url, options: .atomic) }
    }

    private func next() -> (Data, URL)? {
        lock.withLock {
            let work = pending
            pending = nil
            if work == nil { draining = false }
            return work
        }
    }
}

/// Credentials stay in memory. The guest can fetch one scan for its active
/// camera request over loopback using a random, session-local handshake.
@MainActor
private final class MobileQRInbox {
    private let directory: URL
    private let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var pending: (ticket: UInt64, bytes: Data)?
    private var expiry: Task<Void, Never>?
    private var marker: URL { directory.appendingPathComponent("qr-available") }

    init(directory: URL) { self.directory = directory }

    func start() async -> Bool {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { return false }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.receive(connection) ?? connection.cancel() }
        }
        listener.start(queue: .main)
        for _ in 0..<50 {
            if let port = listener.port, port != .any {
                do {
                    try Data("\(port.rawValue)\n\(nonce)".utf8).write(to: directory.appendingPathComponent("qr-bridge"), options: .atomic)
                    return true
                } catch { break }
            }
            if case .failed = listener.state { break }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
        stop()
        return false
    }

    func offer(_ text: String, ticket: UInt64) -> Bool {
        let bytes = Data(text.utf8)
        guard (1...4096).contains(bytes.count), !text.contains("\0"), ticket != 0 else { return false }
        clear()
        pending = (ticket, bytes)
        do { try Data().write(to: marker, options: .atomic) }
        catch { clear(); return false }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.clear()
        }
        return true
    }

    func clear() {
        expiry?.cancel(); expiry = nil
        pending = nil
        try? FileManager.default.removeItem(at: marker)
    }

    func stop() {
        clear()
        connection?.cancel(); connection = nil
        listener?.cancel(); listener = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("qr-bridge"))
    }

    private func receive(_ candidate: NWConnection) {
        guard connection == nil, pending != nil else { candidate.cancel(); return }
        connection = candidate
        candidate.start(queue: .main)
        let timeout = Task { [weak self, weak candidate] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let candidate else { return }
            self?.finish(candidate)
        }
        candidate.receive(minimumIncompleteLength: 52, maximumLength: 52) { [weak self, weak candidate] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let candidate, self.connection === candidate else { return }
                guard let data, data.count == 52, data.prefix(32).elementsEqual(self.nonce.utf8),
                      let ticket = UInt64(String(decoding: data.dropFirst(32), as: UTF8.self)),
                      let pending = self.pending, pending.ticket == ticket,
                      MobileGameIO.readTicket(named: "qr-page", in: self.directory) == ticket else {
                    timeout.cancel(); self.finish(candidate); return
                }
                self.clear()
                let length = pending.bytes.count
                var packet = Data([UInt8(length & 255), UInt8(length >> 8)])
                packet.append(pending.bytes)
                candidate.send(content: packet, completion: .contentProcessed { [weak self, weak candidate] _ in
                    MainActor.assumeIsolated {
                        timeout.cancel()
                        if let candidate { self?.finish(candidate) }
                    }
                })
            }
        }
    }

    private func finish(_ candidate: NWConnection) {
        if connection === candidate { connection = nil }
        candidate.cancel()
    }
}
