import SwiftUI
import AirmaiDXRuntimeCore

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    let canManage: Bool
    let chooseHDD: () -> Void
    @State private var showingHelp = false
    @State private var showingExport = false
    @State private var pendingRemoval: HDDLibraryEntry?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let hdd = model.importedHDD {
                    importedCard(hdd)
                } else {
                    emptyCard
                }
                if model.hasManagedHDD { HDDLaunchPanel() }
                if !model.libraryEntries.isEmpty { managedLibrary }
            }
            .padding(20)
            .frame(maxWidth: 840)
            .frame(maxWidth: .infinity)
        }
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle("游戏库")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("使用指南", systemImage: "questionmark.circle") { showingHelp = true }
                    Button("导出诊断日志", systemImage: "square.and.arrow.up") { showingExport = true }
                } label: { Label("帮助与诊断", systemImage: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showingHelp) {
            NavigationStack { RuntimeStatusView() }
        }
        .supportExport(isPresented: $showingExport)
        .alert("无法完成", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("好", role: .cancel) { model.alertMessage = nil }
        } message: { Text(model.alertMessage ?? "") }
        .alert("删除 HDD 副本？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }), presenting: pendingRemoval) { entry in
            Button("删除副本", role: .destructive) {
                if canManage { model.removeHDD(entry) }
            }
            Button("取消", role: .cancel) { pendingRemoval = nil }
        } message: { entry in
            if entry.gameID != nil {
                Text("将永久删除「\(entry.name)」的应用内副本、该副本的配置和运行数据。原始 HDD 文件夹不会被修改。")
            } else {
                Text("将删除这次未完成导入留下的文件。原始 HDD 文件夹不会被修改。")
            }
        }
    }

    private var managedLibrary: some View {
        RuntimePanel("已导入的 HDD", symbol: "externaldrive") {
            ForEach(model.libraryEntries) { entry in
                let selected = model.importedHDD?.id != nil && model.importedHDD?.id == entry.gameID
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name).font(.body)
                        HStack(spacing: 8) {
                            if let bytes = entry.byteCount {
                                Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                            }
                            if let date = entry.importedAt {
                                Text(date, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if model.removingEntryID == entry.id {
                        ProgressView().accessibilityLabel("正在删除副本")
                    } else if selected && model.hasManagedHDD {
                        Label("当前使用", systemImage: "checkmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.tint)
                    } else if entry.canSelect, let id = entry.gameID {
                        Button("选用") { model.selectHDD(id) }
                            .buttonStyle(.bordered)
                            .disabled(!canManage)
                    }
                    Button(role: .destructive) { pendingRemoval = entry } label: {
                        Label("删除副本", systemImage: "trash")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canManage)
                }
                if model.libraryEntries.last?.id != entry.id { Divider() }
            }
        }
    }

    private var emptyCard: some View {
        RuntimePanel("导入 HDD", symbol: "externaldrive.badge.plus") {
            Text("先解压你自己的 HDD，然后选择包含游戏文件和 AMFS 的外层文件夹。应用会复制一份，原始文件保留不变。")
                .foregroundStyle(.secondary)
            Button(action: chooseHDD) {
                Label("选择 HDD 文件夹", systemImage: "folder")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canManage)
            importFeedback
        }
    }

    private func importedCard(_ hdd: AirmaiDXRuntimeCore.ImportedHDD) -> some View {
        RuntimePanel("当前 HDD", symbol: "checkmark.circle.fill") {
            LabeledContent("名称", value: hdd.name)
            LabeledContent("Unity", value: hdd.unityVersion ?? String(localized: "未识别"))
            LabeledContent("存储", value: model.hasManagedHDD ? String(localized: "应用内副本") : String(localized: "旧版外部路径，请重新导入"))
            LabeledContent("MelonLoader", value: hdd.hasMelonLoader ? String(localized: "已检测") : String(localized: "未检测"))
            LabeledContent("AquaMai", value: hdd.hasAquaMai ? String(localized: "已检测") : String(localized: "未检测"))
            HStack {
                Button("导入其他 HDD", action: chooseHDD)
                if !model.hasManagedHDD {
                    Spacer()
                    Button("移除旧记录", role: .destructive) { model.clearImportedHDD() }
                }
            }
            .buttonStyle(.bordered)
            .disabled(!canManage)
            importFeedback
        }
    }

    @ViewBuilder
    private var importFeedback: some View {
        if model.importing {
            if let progress = model.importProgress {
                if let name = progress.fileName {
                    ProgressView("正在复制 HDD…", value: progress.fraction)
                    Text("\(progress.copiedBytes.formatted(.byteCount(style: .file))) / \(progress.totalBytes.formatted(.byteCount(style: .file)))")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: name)
                        .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                } else {
                    ProgressView("正在更新游戏库…")
                }
            } else {
                ProgressView("正在读取并检查所选文件夹…")
            }
        } else if let issue = model.importIssue {
            VStack(alignment: .leading, spacing: 8) {
                Label("导入失败", systemImage: "exclamationmark.circle")
                    .font(.subheadline.weight(.semibold))
                switch issue {
                case .noFolder:
                    Text("未收到文件夹。请在「文件」中打开包含 Package 和 AMFS 的文件夹，再点「打开」。")
                case .busy:
                    Text("请先停止游戏或等待当前操作完成，然后重新选择文件夹。")
                case .unreadableFolder:
                    Text("无法读取所选文件夹。请在「文件」中将解压后的 HDD 移到「在我的 iPhone／iPad 上」，然后重新选择。")
                case .other(let message):
                    Text(message)
                }
                SupportExportButton()
            }
            .font(.footnote)
        }
    }

}

private struct HDDLaunchPanel: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var runtime: WineRuntimeController
    @EnvironmentObject private var jit: LocalJITController
    @State private var setup: Setup?
    @State private var resume: (id: UUID, mayOpenProxy: Bool)?
    @State private var showingJITGuide = false
    @State private var awaitingProxyReturn: UUID?
    @State private var pendingProxyRequest: UUID?
    @State private var resumeAfterProxy: (id: UUID, connected: Bool)?
    @State private var leftForCard = false
    @State private var checkingProxy = false

    private enum Setup: Identifiable {
        case network(UUID, NetworkSettings)
        case jit(UUID, showFailure: Bool, proxyIssue: JITTunnelConnection.Connection? = nil)

        var id: String {
            switch self {
            case .network: "network"
            case .jit: "jit"
            }
        }
    }

    private var usesAirmaiCardProxy: Bool {
        !runtime.poolReady && model.configuration.jit.method == .builtIn && !JITLocalTunnel.isBundled
            && SigningCapabilities.current.allowsDebugger != false
    }

    var body: some View {
        RuntimePanel("启动", symbol: "play.fill") {
            if let stage = runtime.launchStage, stage != .firstFrame {
                WineStartupIndicator(status: runtime.status, stage: stage)
            } else {
                Text(runtime.status).font(.callout).foregroundStyle(.secondary)
            }
            if !runtime.poolReady {
                if checkingProxy {
                    ProgressView("正在检查数据传输连接…")
                } else if jit.busy {
                    ProgressView(jit.status)
                } else {
                    Text(jit.launchRequirement(using: model.configuration.jit.method))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !jit.hasPairing && model.configuration.jit.method == .builtIn {
                    if !jit.status.isEmpty && !jit.busy {
                        Text(jit.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                Label("本次运行的 JIT 已就绪", systemImage: "checkmark.circle.fill")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                guard let id = model.importedHDD?.id else { return }
                if let draft = model.packageNetworkProfile.launchSetup(for: model.configuration.network) {
                    setup = .network(id, draft)
                } else {
                    launch(id)
                }
            } label: {
                Label("启动 HDD", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.managingHDD || !model.hasManagedHDD || !runtime.linked || runtime.running || runtime.starting
                      || jit.busy || checkingProxy || awaitingProxyReturn != nil)
            if !runtime.linked {
                Text("此构建未包含完整的 Windows 运行内核。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if runtime.launchFailed || jit.failed {
                SupportExportButton().font(.callout)
            }
            if !JITLocalTunnel.isBundled && !runtime.poolReady {
                Button("数据传输与设备配对", systemImage: "questionmark.circle") { showingJITGuide = true }
                    .disabled(jit.busy || checkingProxy || awaitingProxyReturn != nil || runtime.starting || runtime.running)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                if awaitingProxyReturn != nil { leftForCard = true }
                return
            }
            if let resumed = resumeAfterProxy {
                resumeAfterProxy = nil
                if resumed.connected {
                    launch(resumed.id, mayOpenProxy: false, returningFromCard: true)
                } else {
                    setup = .jit(resumed.id, showFailure: false, proxyIssue: .noTunnel)
                }
            } else if let id = awaitingProxyReturn, leftForCard, pendingProxyRequest == nil {
                awaitingProxyReturn = nil
                leftForCard = false
                launch(id, mayOpenProxy: false, returningFromCard: true)
            }
        }
        .onChange(of: jit.airmaiCardProxyReturn) { _, result in
            guard let result, result.requestID == pendingProxyRequest,
                  let id = awaitingProxyReturn else { return }
            pendingProxyRequest = nil
            awaitingProxyReturn = nil
            leftForCard = false
            if scenePhase == .active {
                if result.connected {
                    launch(id, mayOpenProxy: false, returningFromCard: true)
                } else {
                    setup = .jit(id, showFailure: false, proxyIssue: .noTunnel)
                }
            } else {
                resumeAfterProxy = (id, result.connected)
            }
        }
        .sheet(isPresented: $showingJITGuide) { DeviceJITSetupView() }
        .sheet(item: $setup, onDismiss: resumeLaunch) { step in
            switch step {
            case .network(let id, let draft):
                if let hdd = model.importedHDD, hdd.id == id {
                    let profile = model.packageNetworkProfile
                    HDDNetworkSetupView(name: hdd.name, draft: draft, hasHDDServers: profile.hasServerAddresses,
                                        canUseCurrent: profile.canLaunchWithCurrentSettings(model.configuration.network),
                                        canRestorePackage: model.configuration.network.enabled && profile.canLaunchWithCurrentSettings(NetworkSettings()),
                                        packageNeedsSetup: profile.launchSetup(for: NetworkSettings()) != nil) { network in
                        guard model.importedHDD?.id == id, !model.managingHDD else { return }
                        if let network {
                            model.configuration.network = network
                            model.saveRuntimePreferences()
                        }
                        resume = (id, true)
                        setup = nil
                    }
                }
            case .jit(let id, let showFailure, let proxyIssue):
                DeviceJITSetupView(launchContinuation: {
                    resume = (id, proxyIssue == nil && !showFailure)
                    setup = nil
                }, showLaunchFailure: showFailure, proxyIssue: proxyIssue)
            }
        }
    }

    private func resumeLaunch() {
        guard let next = resume else { return }
        resume = nil
        launch(next.id, mayOpenProxy: next.mayOpenProxy)
    }

    private func launch(_ id: UUID, mayOpenProxy: Bool = true, returningFromCard: Bool = false) {
        guard !model.managingHDD, model.importedHDD?.id == id, awaitingProxyReturn == nil,
              !runtime.running, !runtime.starting, !jit.busy, !checkingProxy else { return }
        let method = model.configuration.jit.method
        if !runtime.poolReady, SigningCapabilities.current.allowsDebugger != false,
           method != .builtIn || !jit.hasPairing {
            SupportLogs.shared.record(.setup, "needsSetup", details: ["step": method == .builtIn ? "pairingRequired" : "externalJITRequired"], reset: true)
            setup = .jit(id, showFailure: false)
            return
        }
        let checkProxy = usesAirmaiCardProxy
        checkingProxy = checkProxy
        Task {
            @MainActor func launchIsCurrent() -> Bool {
                model.importedHDD?.id == id && !model.managingHDD && scenePhase == .active
                    && model.configuration.jit.method == method
            }

            var remotePairingPort: UInt16?
            if checkProxy {
                let check = await JITTunnelConnection.waitForConnection(afterReturn: returningFromCard)
                checkingProxy = false
                guard launchIsCurrent() else { return }
                if check.connection != .reachable, !runtime.poolReady {
                    requestProxyHelp(id, connection: check.connection, mayOpenProxy: mayOpenProxy)
                    return
                }
                remotePairingPort = check.remotePairingPort
            }
            var didRetry = false
            while !runtime.poolReady {
                if await jit.prepare(using: method, externalRemotePairingPort: remotePairingPort, retryingConnection: didRetry) {
                    break
                }
                guard launchIsCurrent() else { return }
                guard !didRetry, jit.canRetryExternalConnection else {
                    setup = .jit(id, showFailure: true)
                    return
                }
                didRetry = true
                checkingProxy = true
                SupportLogs.shared.record(.setup, "rediscoveringRemotePairingPort")
                let check = await JITTunnelConnection.waitForConnection(afterReturn: false)
                checkingProxy = false
                guard launchIsCurrent() else { return }
                if check.connection != .reachable, !runtime.poolReady {
                    requestProxyHelp(id, connection: check.connection, mayOpenProxy: false, preserveSetupLog: true)
                    return
                }
                remotePairingPort = check.remotePairingPort
            }
            guard !model.managingHDD, model.importedHDD?.id == id else { return }
            await runtime.startManagedHDD(id: id, configuration: model.configuration, overrides: model.rawConfigurations)
        }
    }

    private func requestProxyHelp(_ id: UUID, connection: JITTunnelConnection.Connection, mayOpenProxy: Bool, preserveSetupLog: Bool = false) {
        SupportLogs.shared.record(.setup, "needsSetup", details: ["step": "airmaiCardLoopbackProxy", "connection": connection.rawValue], reset: !preserveSetupLog)
        guard connection == .noTunnel, mayOpenProxy else {
            setup = .jit(id, showFailure: false, proxyIssue: connection)
            return
        }
        let requestID = UUID()
        guard let url = AirmaiCardJITProxy.enableURL(requestID: requestID) else {
            setup = .jit(id, showFailure: false, proxyIssue: connection)
            return
        }
        awaitingProxyReturn = id
        pendingProxyRequest = requestID
        leftForCard = false
        openURL(url) { accepted in
            guard !accepted, awaitingProxyReturn == id else { return }
            awaitingProxyReturn = nil
            pendingProxyRequest = nil
            leftForCard = false
            setup = .jit(id, showFailure: false, proxyIssue: connection)
        }
    }
}

private struct HDDNetworkSetupView: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    @State var draft: NetworkSettings
    let hasHDDServers: Bool
    let canUseCurrent: Bool
    let canRestorePackage: Bool
    let packageNeedsSetup: Bool
    let finish: (NetworkSettings?) -> Void
    @State private var validationError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("当前 HDD", value: name)
                    Text("刷卡或扫码登录需要与你的游戏服务匹配的 KeyChip 和服务器地址。请填写服务提供的资料。")
                        .foregroundStyle(.secondary)
                }
                Section {
                TextField("KeyChip ID", text: $draft.keychipID)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    if hasHDDServers {
                        Toggle("使用 HDD 自带服务器", isOn: Binding(get: { draft.useHDDServerAddresses == true },
                                                                   set: { draft.useHDDServerAddresses = $0 }))
                    }
                    if draft.useHDDServerAddresses != true {
                        TextField("认证主机", text: $draft.defaultHost)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("AimeDB 主机", text: $draft.aimeDBHost)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                } footer: {
                    if draft.useHDDServerAddresses == true {
                        Text("只保存 KeyChip，服务器地址沿用这份 HDD 的配置。")
                    } else {
                        Text("地址只填写主机名，不带 https:// 或路径。保存只影响当前 HDD。")
                    }
                }
                if let validationError {
                    Section {
                        Label(validationError, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("保存并继续", action: save)
                    if canRestorePackage {
                        Button("使用 HDD 自带配置") {
                            var automatic = draft
                            automatic.enabled = false
                            automatic.keychipID = ""
                            automatic.defaultHost = ""
                            automatic.aimeDBHost = ""
                            automatic.useHDDServerAddresses = nil
                            finish(automatic)
                        }
                    }
                    if canUseCurrent {
                        Button("暂不配置，继续启动") { finish(nil) }
                    }
                } footer: {
                    if canUseCurrent || (canRestorePackage && packageNeedsSetup) {
                        Text("暂不配置时，能否以游客身份游玩取决于这份 HDD。")
                    }
                }
            }
            .navigationTitle("设置 HDD 联网")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }

    private func save() {
        var network = draft
        network.keychipID = network.keychipID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        network.defaultHost = network.defaultHost.trimmingCharacters(in: .whitespacesAndNewlines)
        network.aimeDBHost = network.aimeDBHost.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try network.validateManualFields()
            finish(network)
        } catch {
            validationError = error.localizedDescription
        }
    }
}

