import SwiftUI
import AirmaiDXRuntimeCore

enum ConfigurationFocus: String {
    case machine
    case display
    case input
    case mods

    var title: LocalizedStringResource {
        switch self {
        case .machine: "机台配置"
        case .display: "显示与性能"
        case .input: "输入与手台"
        case .mods: "模组"
        }
    }
}

struct ConfigurationView: View {
    @EnvironmentObject private var model: AppModel
    let focus: ConfigurationFocus?

    init(focus: ConfigurationFocus? = nil) {
        self.focus = focus
    }

    private let columns = [GridItem(.adaptive(minimum: 320, maximum: 560), spacing: 16, alignment: .top)]

    @AppStorage("mobileTouchAssist") private var touchAssist = true
    @AppStorage("mobileTouchRadiusScale") private var touchRadiusScale = 1.25
    @AppStorage("mobileOuterRingExtension") private var outerRingExtension = 0.10

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                if focus == nil || focus == .display { renderPanel }
                if focus == nil || focus == .input { cabinetPanel }
                if focus == nil || focus == .machine {
                    networkPanel
                }
                if focus == nil || focus == .mods { compatibilityPanel }
                if focus == nil || focus == .machine || focus == .mods { filesPanel }
            }
            .padding(16)
            .frame(maxWidth: 1180)
            .frame(maxWidth: .infinity)
        }
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle(focus?.title ?? LocalizedStringResource("配置"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("保存", systemImage: "checkmark") { model.saveConfiguration() }
                    .disabled(model.importedHDD == nil)
            }
        }
        .alert("配置无效", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("好", role: .cancel) { model.alertMessage = nil }
        } message: { Text(model.alertMessage ?? "") }
    }

    private var renderPanel: some View {
        RuntimePanel("显示与性能", symbol: "display") {
            Picker("显示位置", selection: $model.configuration.render.target) {
                ForEach(DisplayTarget.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Picker("Duo 布局", selection: $model.configuration.render.duoLayout) {
                ForEach(DuoLayoutMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Toggle("默认全屏", isOn: $model.configuration.render.fullScreen)
            Toggle("保持画面比例", isOn: $model.configuration.render.preserveAspectRatio)
            Toggle("自动降低内存占用", isOn: $model.configuration.render.usesAutomaticMobileStability)
            if model.configuration.render.usesAutomaticMobileStability {
                Text("内存受限时降低实际渲染分辨率，画面和触控布局保持不变。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Picker("渲染分辨率", selection: resolutionBinding) {
                Text("540 × 960").tag("540x960")
                Text("720 × 1280").tag("720x1280")
                Text("1080 × 1920").tag("1080x1920")
                Text("1440 × 2560").tag("1440x2560")
                Text("2160 × 3840").tag("2160x3840")
                Text("自定义").tag("custom")
            }
            if resolutionBinding.wrappedValue == "custom" {
                HStack {
                    TextField("宽度", value: $model.configuration.render.width, format: .number)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("渲染宽度")
                    Text("×").foregroundStyle(.secondary)
                    TextField("高度", value: $model.configuration.render.height, format: .number)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("渲染高度")
                }
            }
            Picker("画面填充", selection: $model.configuration.render.mode) {
                ForEach(DisplayMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Picker("帧率上限", selection: $model.configuration.render.frameRate) {
                ForEach(FrameRateLimit.allCases, id: \.self) { Text("\($0.rawValue) Hz").tag($0) }
            }
            Toggle("垂直同步", isOn: $model.configuration.render.verticalSync)
            Toggle("性能叠层", isOn: $model.configuration.render.performanceOverlay)
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("渲染比例", value: model.configuration.render.renderScale.formatted(.percent.precision(.fractionLength(0))))
                Slider(value: $model.configuration.render.renderScale, in: 0.5...2.0, step: 0.05)
                    .accessibilityLabel("渲染比例")
            }
        }
    }

    private var cabinetPanel: some View {
        RuntimePanel("输入与手台", symbol: "gamecontroller") {
            Toggle("HDX", isOn: $model.configuration.cabinet.hdxEnabled)
            Toggle("ADX", isOn: $model.configuration.cabinet.adxEnabled)
            Toggle("触控输入", isOn: $model.configuration.cabinet.touchEnabled)
            Toggle(isOn: $touchAssist) {
                Text("触控辅助")
                Text("触控圆覆盖的所有感应区都会响应，快速滑动会补齐经过的区域。")
            }
            .disabled(!model.configuration.cabinet.touchEnabled)
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("触控圆半径", value: touchRadiusScale.formatted(.percent.precision(.fractionLength(0))))
                Slider(value: $touchRadiusScale, in: 0.5...2.5, step: 0.05)
                    .accessibilityLabel("触控圆半径")
            }
            .disabled(!touchAssist || !model.configuration.cabinet.touchEnabled)
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("A 区外缘扩展", value: outerRingExtension.formatted(.percent.precision(.fractionLength(0))))
                Slider(value: $outerRingExtension, in: 0...0.30, step: 0.01)
                    .accessibilityLabel("A 区外缘扩展")
                Text("按游玩圆半径向外扩展 A 区，不改变内侧边界。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(!model.configuration.cabinet.touchEnabled)
            Toggle("灯光输出", isOn: $model.configuration.cabinet.ledEnabled)
            Toggle("实体读卡器", isOn: $model.configuration.cabinet.cardReaderEnabled)
            if SigningCapabilities.current.canUseLocalNFC {
                Toggle("本机 NFC 刷卡", isOn: $model.configuration.cabinet.coreNFCEnabled)
            }
            NavigationLink {
                PhoneReaderView()
            } label: {
                Label("iPhone 读卡器", systemImage: "iphone.radiowaves.left.and.right")
            }
            Toggle("键盘后备输入", isOn: $model.configuration.cabinet.keyboardFallback)
            Toggle("虚拟触摸面板", isOn: $model.configuration.cabinet.dummyTouchPanel)
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("触控灵敏度", value: model.configuration.cabinet.touchSensitivity.formatted(.percent.precision(.fractionLength(0))))
                Slider(value: $model.configuration.cabinet.touchSensitivity, in: 0.25...2.0, step: 0.05)
                    .accessibilityLabel("触控灵敏度")
            }
        }
    }

    private var networkPanel: some View {
        RuntimePanel("网络与 KeyChip", symbol: "network") {
            Toggle("使用手动联网配置", isOn: $model.configuration.network.enabled)
            if model.configuration.network.enabled {
                TextField("KeyChip ID", text: $model.configuration.network.keychipID)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                if model.packageNetworkProfile.hasServerAddresses || model.configuration.network.useHDDServerAddresses == true {
                    Toggle("使用 HDD 自带服务器", isOn: Binding(
                        get: { model.configuration.network.useHDDServerAddresses == true },
                        set: { model.configuration.network.useHDDServerAddresses = $0 }))
                }
                if model.configuration.network.useHDDServerAddresses != true {
                    TextField("认证主机", text: $model.configuration.network.defaultHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                    TextField("AimeDB 主机", text: $model.configuration.network.aimeDBHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                }
                Text("手动联网设置只用于当前 HDD。切换服务时请使用对应的 KeyChip。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                if let id = model.automaticKeyChip {
                    LabeledContent("KeyChip ID", value: id)
                }
                Text("使用当前 HDD 的服务器和 KeyChip。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            TextField("网络接口（自动可留空）", text: $model.configuration.network.interfaceName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            Toggle("传输兼容模式", isOn: $model.configuration.network.transportCompatibility)
        }
    }

    private var compatibilityPanel: some View {
        RuntimePanel("模组与兼容性", symbol: "puzzlepiece.extension") {
            Toggle("MelonLoader", isOn: $model.configuration.compatibility.enableMelonLoader)
            Toggle("AquaMai", isOn: $model.configuration.compatibility.enableAquaMai)
            Toggle("Segatools", isOn: $model.configuration.compatibility.enableSegatools)
            Toggle("允许游客模式", isOn: $model.configuration.compatibility.guestMode)
            Picker("游戏语言与地区", selection: $model.configuration.compatibility.locale) {
                Text(verbatim: "日本語 (ja-JP)").tag("ja-JP")
                Text(verbatim: "简体中文 (zh-CN)").tag("zh-CN")
                Text(verbatim: "English (en-US)").tag("en-US")
            }
            Stepper("音频延迟：\(model.configuration.compatibility.audioLatencyMilliseconds) ms", value: $model.configuration.compatibility.audioLatencyMilliseconds, in: 5...200, step: 5)
            TextField("WINEDEBUG", text: $model.configuration.compatibility.wineDebugChannels)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
        }
    }

    private var filesPanel: some View {
        RuntimePanel("配置文件", symbol: "doc.text") {
            Text("INI、TOML 和 JSON 均可图形编辑。修改按 HDD 独立保存，下次启动时生效。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ForEach(configurationFileNames, id: \.self) { name in
                NavigationLink {
                    RawConfigurationEditor(name: name)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name)
                            Text(fileDescription(name)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.savedConfigurationNames.contains(name) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                .accessibilityLabel("已保存覆盖")
                        } else if !model.hasConfiguration(name) {
                            Text("未找到").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(minHeight: 44)
                }
                .disabled(!model.hasConfiguration(name))
            }
            Button("保存全部配置") { model.saveConfiguration() }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(model.importedHDD == nil)
        }
    }

    private var configurationFileNames: [String] {
        switch focus {
        case .mods: model.supportedConfigurationNames.filter { $0 == "AquaMai.toml" }
        case .machine: model.supportedConfigurationNames.filter { $0 != "AquaMai.toml" }
        default: model.supportedConfigurationNames
        }
    }

    private func fileDescription(_ name: String) -> LocalizedStringResource {
        switch name {
        case "mai2.ini": "游戏、音频与设备"
        case "segatools.ini": "机台、按键、网络与 VFS"
        case "AquaMai.toml": "模组与输入扩展"
        case "config_common.json": "AMDaemon 通用配置"
        case "config_server.json": "AMDaemon 服务端配置"
        case "config_client.json": "AMDaemon 客户端配置"
        default: "配置文件"
        }
    }

    private var resolutionBinding: Binding<String> {
        Binding {
            let value = "\(model.configuration.render.width)x\(model.configuration.render.height)"
            return ["540x960", "720x1280", "1080x1920", "1440x2560", "2160x3840"].contains(value) ? value : "custom"
        } set: { value in
            let parts = value.split(separator: "x").compactMap { Int($0) }
            if parts.count == 2 {
                model.configuration.render.width = parts[0]
                model.configuration.render.height = parts[1]
            }
        }
    }
}

private extension DisplayMode {
    var displayName: LocalizedStringResource {
        switch self {
        case .fit: "完整显示"
        case .fill: "填满屏幕"
        case .stretch: "拉伸填满"
        }
    }
}

private extension DisplayTarget {
    var displayName: LocalizedStringResource {
        switch self {
        case .automatic: "自动选择"
        case .device: "本机屏幕"
        case .external: "外接屏幕"
        case .duoPrimary: "Duo 主屏"
        case .duoCompanion: "Duo 副屏"
        }
    }
}

private extension DuoLayoutMode {
    var displayName: LocalizedStringResource {
        switch self {
        case .automatic: "自动适配"
        case .gameAndControls: "游戏与触控分区"
        case .gameOnly: "仅游戏画面"
        case .controlsOnly: "仅触控与读卡"
        }
    }
}
