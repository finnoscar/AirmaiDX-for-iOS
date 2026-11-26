// SPDX-License-Identifier: GPL-3.0-or-later
import BackgroundTasks
import dnssd
import UIKit
import UserNotifications

@MainActor final class DeviceJITPairing: ObservableObject {
    // BGTaskScheduler registrations live for the process. Reuse one coordinator
    // when the setup sheet is reopened or an iPad shows more than one scene.
    static let shared = DeviceJITPairing()
    private init() {}

    enum Phase: Equatable {
        case idle, advertising, waiting, code(String), paired, failed(String)
    }

    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 27, *) { return true }
        return false
        #endif
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var active = false
    @Published private(set) var backgroundLimited = false
    @Published private(set) var starting = false

    #if !targetEnvironment(simulator)
    private static let serviceType = "_remotepairing-pairable-host._tcp"
    private static let notificationID = "airmai.jit.pairing-code"
    private var pendingStart: UUID?
    private var work: PairingWork?
    private var dns: DNSServiceRef?
    private var timeout: Task<Void, Never>?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTask: BGContinuedProcessingTask?
    private var registeredTaskID: String?
    private var submittedTaskID: String?
    #endif

    func start(save: @escaping @MainActor (Data) throws -> Void) {
        #if !targetEnvironment(simulator)
        guard Self.isSupported, work == nil, !starting else { return }
        backgroundLimited = false
        starting = true
        let id = UUID()
        pendingStart = id
        phase = .advertising
        // Allow the system to show the code while the user enters it in Settings.
        // If notifications are denied the continued-processing UI can still show it.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.pendingStart == id else { return }
                self.pendingStart = nil
                self.starting = false
                self.advertise(save: save)
            }
        }
        #endif
    }

    func cancel() {
        #if !targetEnvironment(simulator)
        pendingStart = nil
        starting = false
        finish(.idle)
        #endif
    }

    #if !targetEnvironment(simulator)
    private func advertise(save: @escaping @MainActor (Data) throws -> Void) {
        var error: UnsafeMutablePointer<CChar>?
        guard let handle = airmai_rppairing_new("AirmaiDX", &error) else {
            airmai_rppairing_string_free(error)
            phase = .failed(String(localized: "无法开启本机配对。请重试。"))
            return
        }
        let job = PairingWork(handle)
        guard publish(job) else {
            airmai_rppairing_free(handle)
            return
        }
        work = job
        active = true
        keepRunningInSettings(for: job.id)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(180)) } catch { return }
            guard let self, self.work?.id == job.id else { return }
            self.finish(.failed(String(localized: "配对超时。准备好后再试一次。")))
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = job.run { [weak self] pin in
                Task { @MainActor in self?.showCode(pin, for: job.id) }
            }
            Task { @MainActor in
                defer { airmai_rppairing_free(job.handle) }
                guard let self, self.work?.id == job.id else { return }
                self.work = nil
                guard self.active else { return }
                switch result {
                case .paired(let data):
                    do {
                        try save(data)
                        self.finish(.paired)
                    } catch {
                        self.finish(.failed(String(localized: "系统已确认配对，但凭据未能保存。请解锁设备后重试。")))
                    }
                case .failed:
                    self.finish(.failed(String(localized: "没有完成配对。请检查验证码，在开发者模式中重新选择 AirmaiDX。")))
                }
            }
        }
    }

    private func publish(_ job: PairingWork) -> Bool {
        var txt = TXTRecordRef()
        TXTRecordCreate(&txt, 0, nil)
        defer { TXTRecordDeallocate(&txt) }
        for index in 0..<airmai_rppairing_txt_count(job.handle) {
            guard let key = airmai_rppairing_txt_key(job.handle, index),
                  let value = airmai_rppairing_txt_value(job.handle, index),
                  TXTRecordSetValue(&txt, key, UInt8(clamping: strlen(value)), value) == kDNSServiceErr_NoError else {
                phase = .failed(String(localized: "无法发布 AirmaiDX 的配对服务。"))
                return false
            }
        }
        var ref: DNSServiceRef?
        let result = DNSServiceRegister(&ref, 0, 0, airmai_rppairing_service_name(job.handle), Self.serviceType,
            nil, nil, airmai_rppairing_port(job.handle).bigEndian,
            TXTRecordGetLength(&txt), TXTRecordGetBytesPtr(&txt),
            { _, _, error, _, _, _, context in
                guard let context else { return }
                let job = Unmanaged<PairingWork>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { job.registrationUpdate?(error) }
            }, Unmanaged.passUnretained(job).toOpaque())
        guard result == kDNSServiceErr_NoError, let ref else {
            phase = .failed(Self.registrationMessage(result))
            return false
        }
        job.registrationUpdate = { [weak self, id = job.id] error in
            guard let self, self.active, self.work?.id == id else { return }
            if error != kDNSServiceErr_NoError {
                self.finish(.failed(Self.registrationMessage(error)))
            } else if self.phase == .advertising {
                self.phase = .waiting
            }
        }
        guard DNSServiceSetDispatchQueue(ref, .main) == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(ref)
            phase = .failed(String(localized: "无法监听本机配对服务。请重试。"))
            return false
        }
        dns = ref
        return true
    }

    private static func registrationMessage(_ code: DNSServiceErrorType) -> String {
        if code == kDNSServiceErr_PolicyDenied {
            return String(localized: "请在系统设置中允许 AirmaiDX 访问本地网络，然后重试。")
        }
        return String(localized: "未能发布配对服务。请打开 Wi‑Fi，然后重试。")
    }

    private func keepRunningInSettings(for id: UUID) {
        grace = UIApplication.shared.beginBackgroundTask(withName: "AirmaiDX pairing") { [weak self] in
            Task { @MainActor in
                guard let self, self.work?.id == id, self.backgroundTask == nil else { return }
                self.finish(.failed(String(localized: "系统暂停了配对。请重新开始，再切换到设置。")))
            }
        }
        guard let bundleID = Bundle.main.bundleIdentifier,
              let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String],
              permitted.contains(bundleID + ".pairing.*") else {
            backgroundLimited = true
            return
        }
        let identifier = bundleID + ".pairing.session"
        if registeredTaskID == nil {
            guard BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: { [weak self] task in
                MainActor.assumeIsolated {
                    guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                    guard let self, self.active else { task.setTaskCompleted(success: false); return }
                    self.attach(task)
                }
            }) else { backgroundLimited = true; return }
            registeredTaskID = identifier
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: String(localized: "正在等待 AirmaiDX 配对"), subtitle: String(localized: "设置 › 隐私与安全性 › 开发者模式"))
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            submittedTaskID = identifier
        } catch { backgroundLimited = true }
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        let id = work?.id
        backgroundTask = task
        task.progress.totalUnitCount = 2
        if case .code(let pin) = phase { updateBackgroundCode(pin) }
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.work?.id == id else { return }
                self.finish(.failed(String(localized: "系统停止了后台配对。请重试。")))
            }
        }
        endGrace()
    }

    private func showCode(_ pin: String, for id: UUID) {
        guard active, work?.id == id, (4...8).contains(pin.utf8.count),
              pin.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
        phase = .code(pin)
        updateBackgroundCode(pin)
        if UIApplication.shared.applicationState != .active {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "AirmaiDX 配对码：\(pin)")
            content.body = String(localized: "在系统开发者模式的配对对话框输入此码。")
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: nil))
        }
    }

    private func updateBackgroundCode(_ pin: String) {
        backgroundTask?.updateTitle(String(localized: "AirmaiDX 配对码：\(pin)"), subtitle: String(localized: "在系统配对对话框输入此码"))
        backgroundTask?.progress.completedUnitCount = 1
    }

    private func finish(_ next: Phase) {
        guard active || next == .idle else { return }
        active = false
        if let dns { DNSServiceRefDeallocate(dns); self.dns = nil }
        if let work { airmai_rppairing_cancel(work.handle) }
        timeout?.cancel()
        timeout = nil
        if let submittedTaskID { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: submittedTaskID) }
        submittedTaskID = nil
        backgroundTask?.setTaskCompleted(success: next == .paired)
        backgroundTask = nil
        endGrace()
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
        phase = next
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        let token = grace
        grace = .invalid
        UIApplication.shared.endBackgroundTask(token)
    }
    #endif
}

#if !targetEnvironment(simulator)
// main owns the handle; Rust accepts on the worker and supports cancellation
// from main. Only free after the worker has returned and mDNS is deregistered.
private final class PairingWork: @unchecked Sendable {
    enum Result: Sendable { case paired(Data), failed }
    private final class PinRelay {
        let receive: @Sendable (String) -> Void
        init(_ receive: @escaping @Sendable (String) -> Void) { self.receive = receive }
    }
    let handle: OpaquePointer
    let id = UUID()
    @MainActor var registrationUpdate: ((DNSServiceErrorType) -> Void)?
    init(_ handle: OpaquePointer) { self.handle = handle }

    func run(onCode: @escaping @Sendable (String) -> Void) -> Result {
        let relay = Unmanaged.passRetained(PinRelay(onCode))
        defer { relay.release() }
        var bytes: UnsafeMutablePointer<UInt8>?
        var length = 0
        var error: UnsafeMutablePointer<CChar>?
        let result = airmai_rppairing_accept(handle, { code, context in
            guard let code, let context else { return }
            Unmanaged<PinRelay>.fromOpaque(context).takeUnretainedValue().receive(String(cString: code))
        }, relay.toOpaque(), &bytes, &length, nil, &error)
        defer {
            airmai_rppairing_bytes_free(bytes, length)
            airmai_rppairing_string_free(error)
        }
        guard result == 0, let bytes, (1...1_048_576).contains(length) else { return .failed }
        return .paired(Data(bytes: bytes, count: length))
    }
}
#endif
