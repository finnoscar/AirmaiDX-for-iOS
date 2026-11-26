import SwiftUI
import UniformTypeIdentifiers
import AirmaiDXRuntimeCore

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var runtime: WineRuntimeController
    @EnvironmentObject private var jit: LocalJITController
    @State private var showingImporter = false
    @State private var showingHelp = false
    @State private var showingExport = false
    @State private var pendingRemoval: HDDLibraryEntry?

    private var canManage: Bool {
        !model.managingHDD && !runtime.running && !runtime.starting && !jit.busy
    }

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
                if model.importing {
                    if let progress = model.importProgress {
                        ProgressView(value: progress.fraction)
                        Text("\(progress.copiedBytes.formatted(.byteCount(style: .file))) / \(progress.totalBytes.formatted(.byteCount(style: .file)))")
                            .font(.caption).foregroundStyle(.secondary)
                        Group {
                            if let name = progress.fileName { Text(verbatim: name) }
                            else { Text("导入完成") }
                        }
                        .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    } else {
                        ProgressView("正在检查文件…")
                    }
                }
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
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result, canManage { model.importHDD(from: url) }
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                SupportLogs.shared.record(.importing, "failed", details: HDDUserDiagnostics.failure(error), reset: true)
                model.alertMessage = error.localizedDescription
            }
        }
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
            Button {
                showingImporter = true
            } label: {
                HStack {
                    if model.importing { ProgressView().controlSize(.small) }
                    Label(model.importing ? LocalizedStringResource("正在导入…") : LocalizedStringResource("选择 HDD 文件夹"), systemImage: "folder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canManage)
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
                Button("导入其他 HDD") { showingImporter = true }
                if !model.hasManagedHDD {
                    Spacer()
                    Button("移除旧记录", role: .destructive) { model.clearImportedHDD() }
                }
            }
            .buttonStyle(.bordered)
            .disabled(!canManage)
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
    @State private var resumeID: UUID?
    @State private var showingJITGuide = false
    @State private var showingVPNDownload = false
    @State private var awaitingVPNReturn: UUID?
    @State private var leftForVPN = false

    private enum Setup: Identifiable {
        case network(UUID, NetworkSettings)
        case jit(UUID, showFailure: Bool)

        var id: String {
            switch self {
            case .network: "network"
            case .jit: "jit"
            }
        }
    }

    private var needsExternalVPN: Bool {
        !runtime.poolReady && model.configuration.jit.method == .builtIn && !JITLocalTunnel.isBundled
            && SigningCapabilities.current.allowsDebugger != false && !ExternalJITVPN.hasDebugRoute
    }

    var body: some View {
        RuntimePanel("启动", symbol: "play.fill") {
            if let stage = runtime.launchStage, stage != .firstFrame {
                WineStartupIndicator(status: runtime.status, stage: stage)
            } else {
                Text(runtime.status).font(.callout).foregroundStyle(.secondary)
            }
            if !runtime.poolReady {
                if jit.busy {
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
                if needsExternalVPN && !ExternalJITVPN.isInstalled {
                    showingVPNDownload = true
                    return
                }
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
            .disabled(model.managingHDD || !model.hasManagedHDD || !runtime.linked || runtime.running || runtime.starting || jit.busy || awaitingVPNReturn != nil)
            if !runtime.linked {
                Text("此构建未包含完整的 Windows 运行内核。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if runtime.launchFailed || jit.failed {
                SupportExportButton().font(.callout)
            }
            if !JITLocalTunnel.isBundled && !runtime.poolReady {
                Button("LocalDevVPN 与设备配对", systemImage: "questionmark.circle") { showingJITGuide = true }
                    .disabled(jit.busy || runtime.starting || runtime.running)
            }
        }
        .localDevVPNDownloadPrompt(isPresented: $showingVPNDownload)
        .onChange(of: scenePhase) { _, phase in
            guard let id = awaitingVPNReturn else { return }
            if phase == .background {
                leftForVPN = true
            } else if phase == .active && leftForVPN {
                awaitingVPNReturn = nil
                leftForVPN = false
                launch(id, mayOpenVPN: false)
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
                        resumeID = id
                        setup = nil
                    }
                }
            case .jit(let id, let showFailure):
                DeviceJITSetupView(launchContinuation: {
                    resumeID = id
                    setup = nil
                }, showLaunchFailure: showFailure)
            }
        }
    }

    private func resumeLaunch() {
        guard let id = resumeID else { return }
        resumeID = nil
        launch(id)
    }

    private func launch(_ id: UUID, mayOpenVPN: Bool = true) {
        guard !model.managingHDD, model.importedHDD?.id == id,
              !runtime.running, !runtime.starting, !jit.busy else { return }
        let method = model.configuration.jit.method
        if needsExternalVPN {
            if !ExternalJITVPN.isInstalled {
                showingVPNDownload = true
            } else if mayOpenVPN {
                awaitingVPNReturn = id
                leftForVPN = false
                openURL(ExternalJITVPN.connectURL) { accepted in
                    guard !accepted, awaitingVPNReturn == id else { return }
                    awaitingVPNReturn = nil
                    leftForVPN = false
                    setup = .jit(id, showFailure: false)
                }
            } else {
                setup = .jit(id, showFailure: false)
            }
            return
        }
        if !runtime.poolReady, method != .builtIn || !jit.hasPairing {
            SupportLogs.shared.record(.setup, "needsSetup", details: ["step": method == .builtIn ? "pairingRequired" : "externalJITRequired"], reset: true)
            setup = .jit(id, showFailure: false)
            return
        }
        Task {
            if !runtime.poolReady, !(await jit.prepare(using: method)) {
                setup = .jit(id, showFailure: true)
                return
            }
            guard !model.managingHDD, model.importedHDD?.id == id else { return }
            await runtime.startManagedHDD(id: id, configuration: model.configuration, overrides: model.rawConfigurations)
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

