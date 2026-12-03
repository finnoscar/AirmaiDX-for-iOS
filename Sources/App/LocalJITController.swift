import Foundation
import UIKit
import Security
import AirmaiDXRuntimeCore

@_silgen_name("airmai_local_jit_prepare") private func nativeLocalJITPrepare() -> Int64
@_silgen_name("airmai_wine_pool_ready") private func localPoolReady() -> Bool

@objc private protocol LocalExtensionFactory {
    @objc(extensionWithIdentifier:error:) func find(_ identifier: String) throws -> AnyObject
}
@objc private protocol LocalExtension {
    @objc(beginExtensionRequestWithInputItems:completion:) func begin(_ items: [Any], completion: @escaping (NSUUID?) -> Void)
    @objc(setRequestCompletionBlock:) func onCompletion(_ block: @escaping (NSUUID?, [Any]?) -> Void)
    @objc(setRequestCancellationBlock:) func onCancellation(_ block: @escaping (NSUUID?, NSError?) -> Void)
    @objc(setRequestInterruptionBlock:) func onInterruption(_ block: @escaping (NSUUID?) -> Void)
}

@MainActor final class LocalJITController: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    @Published private(set) var status = ""
    @Published private(set) var helperDiagnostic: String?
    @Published private(set) var hasPairing = false
    @Published private(set) var ready = false
    private(set) var canRetryExternalConnection = false
    private var helper: AnyObject?
    private var response: LocalJITRequest.Response?
    private var requestFinished = false
    private var activeRequestID: UUID?
    private static let pairingQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.airmai.local-jit",
        kSecAttrAccount as String: "remote-pairing"
    ]
    private static func pairingData() -> Data? {
        var query = pairingQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    init() {
        hasPairing = Self.pairingData() != nil
    }

    func launchRequirement(using method: JITMethod) -> String {
        switch method {
        case .builtIn:
            if hasPairing {
                return JITLocalTunnel.isBundled
                    ? String(localized: "启动时会自动准备 JIT。首次使用请允许 AirmaiDX 添加本机调试连接。")
                    : String(localized: "启动时会自动准备本次运行的 JIT。请保持 LocalDevVPN 开启。")
            }
            if DeviceJITPairing.isSupported {
                return JITLocalTunnel.isBundled ? String(localized: "首次使用需在本机完成配对。") : String(localized: "首次使用需在本机完成配对并开启 LocalDevVPN。")
            }
            return String(localized: "此系统需导入设备配对文件，或使用 Mac 调试器。本机配对需 iOS 或 iPadOS 27 及以上。")
        case .waitForDebugger:
            return String(localized: "在 Mac 上为本次运行准备 JIT，再点启动 HDD。此方式不需要 LocalDevVPN。")
        case .stikDebug:
            return String(localized: "在外部调试工具里为本次运行准备 JIT，再返回启动 HDD。")
        }
    }

    func importPairing(_ url: URL) {
        guard !busy else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            guard (1...1_048_576).contains(values.fileSize ?? 0) else { throw CocoaError(.fileReadCorruptFile) }
            let data = try Data(contentsOf: url)
            try storePairing(data)
        } catch {
            status = String(localized: "配对文件导入失败：\(error.localizedDescription)")
            SupportLogs.shared.record(.setup, "failed", details: HDDUserDiagnostics.failure(error).merging(["step": "importPairing"]) { _, new in new })
        }
    }

    func storePairing(_ data: Data) throws {
        guard !busy else { throw failure(String(localized: "正在准备 JIT，请稍后重试。")) }
        guard (1...1_048_576).contains(data.count),
              let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              (values["public_key"] as? Data)?.count == 32,
              (values["private_key"] as? Data)?.count == 32,
              let identifier = values["identifier"] as? String, !identifier.isEmpty else {
            throw failure(String(localized: "不是有效的调试配对凭据。"))
        }
        // Neither Files nor Windows processes should be able to read this credential.
        let update: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result = SecItemUpdate(Self.pairingQuery as CFDictionary, update as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(Self.pairingQuery.merging(update) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw failure(String(localized: "无法保存设备配对（\(result)）")) }
        hasPairing = true
        status = JITLocalTunnel.isBundled
            ? String(localized: "设备已配对。返回后可直接点「启动 HDD」。")
            : String(localized: "设备已配对。开启 LocalDevVPN 后，可直接点「启动 HDD」。")
    }

    @discardableResult
    func refreshPreparedPool() -> Bool {
        guard localPoolReady() else { return false }
        ready = true
        status = String(localized: "JIT 已就绪")
        return true
    }

    func prepare(using method: JITMethod, externalRemotePairingPort: UInt16? = nil, retryingConnection: Bool = false) async -> Bool {
        guard !busy else { return false }
        failed = false
        helperDiagnostic = nil
        canRetryExternalConnection = false
        if refreshPreparedPool() {
            SupportLogs.shared.record(.setup, "ready", reset: !retryingConnection)
            return true
        }
        var signingDetails = SigningCapabilities.current.diagnosticDetails
        signingDetails["method"] = method == .builtIn ? "onDevice" : method == .waitForDebugger ? "macDebugger" : "externalDebugger"
        let externalConnectionVerified = externalRemotePairingPort != nil
        if let port = externalRemotePairingPort {
            signingDetails["externalDebugPortReachable"] = "true"
            signingDetails["remotePairingPort"] = String(port)
        }
        SupportLogs.shared.record(.setup, "preparing", details: signingDetails, reset: !retryingConnection)
        if SigningCapabilities.current.allowsDebugger == false {
            status = String(localized: "当前签名不允许开启 JIT。请使用开发签名重新安装，并在签名工具中保留调试权限（get-task-allow）。不要删除 App，以免丢失已导入的游戏。")
            return setupFailure("debugSigningRequired", details: signingDetails)
        }
        if method == .builtIn, JITLocalTunnel.isBundled, SigningCapabilities.current.packetTunnel == false {
            status = String(localized: "当前签名不支持内置调试连接。免费 Apple ID 请安装 Personal 版，并开启 LocalDevVPN 后再启动。")
            return setupFailure("tunnelSigningRequired", details: signingDetails)
        }
        switch method {
        case .builtIn: break
        case .waitForDebugger:
            status = String(localized: "正在等待 Mac 调试器为本次运行准备 JIT。准备完成后再点启动。")
            return setupFailure("notReady")
        case .stikDebug:
            status = String(localized: "外部调试工具尚未准备好 JIT。请改用「自动准备」，或连接 Mac 调试器。")
            return setupFailure("notReady")
        }
        guard hasPairing else {
            status = String(localized: "请先打开「JIT 设置」，完成此设备的配对。")
            return setupFailure("pairingRequired")
        }
        guard !DebuggerJITStatus.current().debuggerAttached else {
            status = String(localized: "请先断开 Mac 调试器，再使用本机 JIT。"); return setupFailure("debuggerAttached")
        }
        busy = true
        let idle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            activeRequestID = nil; busy = false; helper = nil
            UIApplication.shared.isIdleTimerDisabled = idle
        }
        let requestID = UUID()
        activeRequestID = requestID
        requestFinished = false; response = nil
        var tunnelLease: JITLocalTunnel.Lease?
        defer { tunnelLease?.end() }
        var step = "loadPairing"
        var preparationCode: Int64?
        do {
            guard let pairing = Self.pairingData() else { throw failure(String(localized: "无法读取设备配对。请解锁设备，必要时重新配对。")) }
            step = "openJITExtension"
            guard let plugin = Bundle.main.builtInPlugInsURL?.appendingPathComponent("AirmaiJITHelper.appex"),
                  let identifier = Bundle(url: plugin)?.bundleIdentifier,
                  let scriptURL = Bundle.main.url(forResource: "airmai-local-jit", withExtension: "js") else {
                throw failure(String(localized: "此安装包缺少本机 JIT 组件。"))
            }
            _ = dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW)
            guard let cls = NSClassFromString("NSExtension") else { throw failure(String(localized: "系统未提供扩展启动接口。")) }
            let factory = unsafeBitCast(cls as AnyObject, to: LocalExtensionFactory.self)
            let extensionObject = try factory.find(identifier)
            helper = extensionObject
            let channel = unsafeBitCast(extensionObject, to: LocalExtension.self)
            channel.onCompletion { [weak self] _, items in
                let data = (items?.first as? NSExtensionItem)?.userInfo?[LocalJITRequest.responseKey] as? Data
                let answer = data.flatMap { try? JSONDecoder().decode(LocalJITRequest.Response.self, from: $0) }
                Task { @MainActor in
                    self?.finish(requestID, with: answer ?? .init(success: false, message: String(localized: "JIT 扩展未返回结果")))
                }
            }
            channel.onCancellation { [weak self] _, error in
                let message = error?.localizedDescription ?? String(localized: "JIT 扩展已取消")
                Task { @MainActor in self?.finish(requestID, with: .init(success: false, message: message)) }
            }
            channel.onInterruption { [weak self] _ in
                Task { @MainActor in self?.finish(requestID, with: .init(success: false, message: String(localized: "JIT 扩展中断"))) }
            }
            if JITLocalTunnel.isBundled {
                step = "startBuiltInConnection"
                status = String(localized: "正在启动 AirmaiDX 本机调试连接…")
                do { tunnelLease = try await JITLocalTunnel.connect() }
                catch { throw failure(String(localized: "无法启用内置调试连接。请允许添加 VPN 配置，并确认安装签名保留了 Network Extensions 权限。\(error.localizedDescription)")) }
            }
            let request = LocalJITRequest(pid: getpid(), pairing: pairing,
                script: try Data(contentsOf: scriptURL).base64EncodedString(), remotePairingPort: externalRemotePairingPort)
            let item = NSExtensionItem(); item.userInfo = [LocalJITRequest.requestKey: try JSONEncoder().encode(request)]
            status = JITLocalTunnel.isBundled ? String(localized: "正在连接本机调试服务…") : String(localized: "正在通过 LocalDevVPN 连接本机调试服务…")
            step = JITLocalTunnel.isBundled ? "attachThroughBuiltInConnection" : "attachThroughLocalDevVPN"
            channel.begin([item]) { [weak self] uuid in
                if uuid == nil {
                    Task { @MainActor in self?.finish(requestID, with: .init(success: false, message: String(localized: "无法启动 JIT 扩展"))) }
                }
            }
            let deadline = Date().addingTimeInterval(120)
            while !DebuggerJITStatus.current().debuggerAttached && !requestFinished && Date() < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            if requestFinished {
                helperDiagnostic = response?.message
                if externalConnectionVerified {
                    canRetryExternalConnection = response?.canRetryConnection == true
                        && !DebuggerJITStatus.current().debuggerAttached && !localPoolReady()
                    switch response?.failure {
                    case .pairing:
                        throw failure(String(localized: "设备未接受当前的配对。请在 JIT 设置中重新配对。"))
                    case .developerImage:
                        throw failure(String(localized: "VPN 调试端口已可达，但系统调试组件未准备好。请查看连接详情后重试。"))
                    default:
                        throw failure(String(localized: "VPN 调试端口已可达，但调试服务未能连接。请查看连接详情后重试。"))
                    }
                }
                throw failure(JITLocalTunnel.isBundled
                    ? String(localized: "无法连接本机调试服务。请检查开发者模式和设备配对，再试一次。")
                    : String(localized: "无法通过 LocalDevVPN 连接调试服务。请确认 VPN 已连接、开发者模式已开启，再试一次。"))
            }
            guard DebuggerJITStatus.current().debuggerAttached else {
                if externalConnectionVerified {
                    throw failure(String(localized: "VPN 调试端口已可达，但调试服务未能连接。请查看连接详情后重试。"))
                }
                throw failure(JITLocalTunnel.isBundled
                    ? String(localized: "本机调试超时。请检查开发者模式、配对状态，以及是否有其他 VPN 正在使用。")
                    : String(localized: "连接超时。请检查 LocalDevVPN 已连接、设备已配对且开发者模式开启。"))
            }
            step = "prepareExecutableMemory"
            status = String(localized: "正在本机准备可执行内存…")
            let result = await Task.detached(priority: .userInitiated) { nativeLocalJITPrepare() }.value
            preparationCode = result
            while !requestFinished && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            guard result == 1, requestFinished, response?.success == true, localPoolReady(),
                  !DebuggerJITStatus.current().debuggerAttached else {
                if response?.success == false { helperDiagnostic = response?.message }
                throw failure(String(localized: "JIT 准备未完成（\(result)）"))
            }
            SupportLogs.shared.record(.setup, "ready")
            ready = true; status = String(localized: "JIT 已就绪"); return true
        } catch {
            status = error.localizedDescription
            var details = HDDUserDiagnostics.failure(error)
            if let preparationCode { details["nativeCode"] = String(preparationCode) }
            if let category = response?.failure { details["helperFailure"] = category.rawValue }
            return setupFailure(step, details: details)
        }
    }

    private func setupFailure(_ step: String, details: [String: String] = [:]) -> Bool {
        failed = true
        SupportLogs.shared.record(.setup, "failed", details: details.merging(["step": step]) { _, new in new })
        return false
    }

    private func finish(_ id: UUID, with result: LocalJITRequest.Response) {
        guard activeRequestID == id, !requestFinished else { return }
        response = result
        requestFinished = true
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "AirmaiLocalJIT", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
