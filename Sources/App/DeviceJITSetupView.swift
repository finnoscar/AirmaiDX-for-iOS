import SwiftUI
import UniformTypeIdentifiers
import UIKit
import AirmaiDXRuntimeCore

struct DeviceJITSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var jit: LocalJITController
    @ObservedObject private var pairing = DeviceJITPairing.shared
    @State private var importingPairing = false
    @State private var importStatus: String?
    @State private var checkFailed = false
    @State private var vpnCanOpen = false
    @State private var vpnOpenFailed = false
    var launchContinuation: (() -> Void)?
    var showLaunchFailure = false
    var vpnIssue: ExternalJITVPN.Connection?

    private var method: JITMethod {
        launchContinuation == nil ? .builtIn : model.configuration.jit.method
    }

    var body: some View {
        NavigationStack {
            Form {
                if SigningCapabilities.current.personalBuild {
                    Section {
                        DisclosureGroup("签名与读卡说明") {
                            Text("免费 Apple ID 签名每 7 天到期。续签时用同一账号和 App ID 覆盖安装，保留已导入的 HDD。")
                            Text("此版本不支持本机 NFC 刷卡。可使用 Airmai Card 读卡，或使用游戏支持的扫码登录。")
                        }
                    }
                }
                if launchContinuation != nil {
                    Section {
                        if method == .builtIn && !jit.hasPairing {
                            Text("首次使用需要设备配对。以后启动游戏时会自动准备 JIT。")
                        }
                        DisclosureGroup("其他 JIT 方式") {
                            Picker("JIT 准备方式", selection: $model.configuration.jit.method) {
                                Text(JITMethod.builtIn.displayName).tag(JITMethod.builtIn)
                                Text(JITMethod.waitForDebugger.displayName).tag(JITMethod.waitForDebugger)
                                Text(JITMethod.stikDebug.displayName).tag(JITMethod.stikDebug)
                            }
                            .disabled(pairing.active || pairing.starting || jit.busy)
                            .onChange(of: method) {
                                checkFailed = false
                                model.saveRuntimePreferences()
                            }
                        }
                    }
                }
                if method == .builtIn {
                    if !JITLocalTunnel.isBundled { localDevVPNSection }
                    pairingSections
                    if JITLocalTunnel.isBundled { builtInConnectionSection }
                } else {
                    Section("准备 JIT") {
                        Text(jit.launchRequirement(using: method))
                        if method == .waitForDebugger {
                            Text("用数据线连接并解锁设备。在 Mac 的 Xcode 工程中选择「AirmaiDX JIT Probe」和这台设备，然后点运行。准备好后，在设备上点「启动 HDD」。")
                        } else {
                            Text("外部工具需要为 AirmaiDX 当前进程准备 JIT。若无法完成，请切换到「自动准备」。")
                        }
                    }
                }
                if let launchContinuation {
                    if showLaunchFailure && method == .builtIn && jit.failed && !jit.status.isEmpty {
                        Section {
                            Label(jit.status, systemImage: "exclamationmark.circle")
                            if let diagnostic = jit.helperDiagnostic {
                                DisclosureGroup("连接详情") {
                                    Text(verbatim: diagnostic)
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            SupportExportButton()
                        }
                    }
                    if checkFailed {
                        Section {
                            Label("本次运行的 JIT 还没就绪。完成上面的步骤后再检查。", systemImage: "exclamationmark.circle")
                        }
                    }
                    Section {
                        Button(method == .builtIn ? LocalizedStringResource("继续启动 HDD") : LocalizedStringResource("检查并继续")) {
                            if jit.refreshPreparedPool() || (method == .builtIn && jit.hasPairing) {
                                launchContinuation()
                            } else {
                                checkFailed = true
                            }
                        }
                        .disabled(jit.busy || pairing.active || pairing.starting || (method == .builtIn && !jit.hasPairing && !jit.ready))
                    }
                }
            }
            .navigationTitle(launchContinuation == nil ? LocalizedStringResource("JIT 设置") : LocalizedStringResource("准备 JIT"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(pairing.active || pairing.starting || launchContinuation != nil ? LocalizedStringResource("取消") : LocalizedStringResource("完成")) {
                        if pairing.active || pairing.starting { pairing.cancel() }
                        else { dismiss() }
                    }
                }
            }
            .onChange(of: scenePhase, initial: true) {
                if scenePhase == .active {
                    vpnCanOpen = ExternalJITVPN.isInstalled
                    if vpnCanOpen { vpnOpenFailed = false }
                    if jit.refreshPreparedPool() { checkFailed = false }
                }
            }
            .onChange(of: pairing.phase) { previous, phase in
                switch phase {
                case .advertising: SupportLogs.shared.record(.setup, "pairing", reset: true)
                case .waiting: SupportLogs.shared.record(.setup, "waitingForSystemConfirmation")
                case .code: SupportLogs.shared.record(.setup, "waitingForCodeEntry")
                case .paired: SupportLogs.shared.record(.setup, "ready", details: ["step": "paired"])
                case .failed: SupportLogs.shared.record(.setup, "failed", details: ["step": "devicePairing"])
                case .idle:
                    if previous != .idle { SupportLogs.shared.record(.setup, "cancelled") }
                }
            }
            .interactiveDismissDisabled(pairing.active || pairing.starting)
            .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.propertyList, .data]) { result in
                switch result {
                case .success(let url):
                    jit.importPairing(url)
                    importStatus = jit.status
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { importStatus = error.localizedDescription }
                }
            }
        }
    }

    private var localDevVPNSection: some View {
        Section("LocalDevVPN") {
            if vpnIssue == .remotePairingPortUnavailable {
                Label("VPN 可用，iOS 调试服务未响应", systemImage: "exclamationmark.circle")
                Text("请保持 Wi-Fi 和 LocalDevVPN 连接。如果开启了蜂窝数据，先暂时关闭再重试。若仍失败，请确认系统的开发者模式已开启。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if vpnIssue == .debugPortUnavailable {
                Label("本机调试端口未响应", systemImage: "exclamationmark.circle")
                Text("即使 LocalDevVPN 显示已连接，调试端口也可能暂时不可用。请确认 AirmaiDX 的本地网络权限已开启，连接 Wi-Fi 后再试。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if vpnIssue == .noTunnel {
                Label("未检测到 LocalDevVPN 的调试路由", systemImage: "exclamationmark.circle")
            }
            if vpnCanOpen {
                Button("打开 LocalDevVPN", systemImage: "arrow.up.forward.app") {
                    openURL(ExternalJITVPN.connectURL) { accepted in vpnOpenFailed = !accepted }
                }
            } else {
                Link(destination: ExternalJITVPN.storeURL) {
                    Label("在 App Store 获取 LocalDevVPN", systemImage: "arrow.down.app")
                }
            }
            if vpnOpenFailed {
                Text("无法打开 LocalDevVPN。请从主屏幕手动打开。")
                    .foregroundStyle(.secondary)
            }
            if vpnIssue == nil && !jit.hasPairing {
                Text("打开 LocalDevVPN 并连接，然后返回这里完成设备配对。启动游戏时请保持 VPN 连接。")
            }
            DisclosureGroup("LocalDevVPN 连不上？") {
                Text("检查 Wi-Fi 与 AirmaiDX 的本地网络权限。如果正在使用其他 VPN，请先断开它，再连接 LocalDevVPN。请保留 LocalDevVPN 的默认网络设置。")
                Text("如果 App Store 显示此 App 在当前地区不可用，请先确认你的 Apple ID 所用的 App Store 地区。")
            }
        }
    }

    private var builtInConnectionSection: some View {
        Section {
            Label("AirmaiDX 内置调试连接", systemImage: "network.badge.shield.half.filled")
        } header: {
            Text("本机调试连接")
        } footer: {
            Text("首次启动请允许 AirmaiDX 添加 VPN 配置。该连接只用于本机调试，准备好 JIT 后会关闭。如果连接失败，请检查是否有其他 VPN 正在运行。")
        }
    }

    @ViewBuilder private var pairingSections: some View {
        Section("设备配对") {
            if jit.hasPairing {
                Label("已保存配对", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if !jit.hasPairing && !pairing.active && !pairing.starting {
                Label("打开「设置 → 隐私与安全性 → 开发者模式」。如果系统要求重启，重启后确认开启，再回到 AirmaiDX。", systemImage: "1.circle")
            }
            if DeviceJITPairing.isSupported {
                if !jit.hasPairing && !pairing.active && !pairing.starting {
                    Label("点下方的「在本机开始配对」，并允许访问本地网络。", systemImage: "2.circle")
                }
                if !pairing.active && !pairing.starting {
                    Button(jit.hasPairing ? LocalizedStringResource("重新配对") : LocalizedStringResource("在本机开始配对")) {
                        pairing.start { try jit.storePairing($0) }
                    }
                }
                pairingStatus
            } else {
                Text("本机配对需要搭载 iOS 或 iPadOS 27 及以上的真机。此版本可导入预先生成的调试配对文件。")
                    .foregroundStyle(.secondary)
            }
        }
        Section("其他设置方式") {
            Button("导入设备配对文件") { importingPairing = true }
                .disabled(jit.busy || pairing.active || pairing.starting)
            if let importStatus { Text(importStatus).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var pairingStatus: some View {
        switch pairing.phase {
        case .idle, .paired: EmptyView()
        case .advertising: ProgressView("正在开启配对…")
        case .waiting:
            Label("等待系统确认", systemImage: "iphone.and.arrow.forward")
            Text("前往「设置 → 隐私与安全性 → 开发者模式」，选择 AirmaiDX。验证码会显示在 AirmaiDX 或系统通知中。")
                .foregroundStyle(.secondary)
            if pairing.backgroundLimited {
                Text("系统只允许 AirmaiDX 短时间在后台等待。请尽快在设置中选择 AirmaiDX。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .code(let pin):
            LabeledContent("配对码") {
                Text(pin).font(.title2.monospacedDigit()).textSelection(.enabled)
            }
            Text("回到系统配对对话框，输入此验证码。")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .foregroundStyle(.secondary)
            Button("打开 AirmaiDX 系统设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
        }
    }
}

extension View {
    func localDevVPNDownloadPrompt(isPresented: Binding<Bool>) -> some View {
        modifier(LocalDevVPNDownloadPrompt(isPresented: isPresented))
    }
}

private struct LocalDevVPNDownloadPrompt: ViewModifier {
    @Environment(\.openURL) private var openURL
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.alert("需要安装 LocalDevVPN", isPresented: $isPresented) {
            Button("在 App Store 获取 LocalDevVPN") { openURL(ExternalJITVPN.storeURL) }
            Button("稍后", role: .cancel) {}
        }
    }
}
